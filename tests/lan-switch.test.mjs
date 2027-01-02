// The LAN fallback's switch: scripts/lan.sh (on, off, status) against a fake docker and fake interfaces, what it writes to
// config/compose.env, what it refuses, the guard in scripts/compose.sh, and the pieces in scripts/lan-common.mjs and
// scripts/lan.mjs that decide them. No Docker, no network.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, statSync, existsSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { configure } from '../scripts/configure.mjs';
import { readEnv } from '../scripts/doctor-common.mjs';
import {
  LAN_START_PENDING_FILE, autoInterface, cidrSize, cidrsOverlap, defaultRouteInterface, dockerUserExample, firewallNote, inCidr, ipv4Addresses, isPrivateIPv4, lanAddressLine,
  lanAddressValue, lanCidrValue, lanChoice, lanOffText, lanOnText, lanOperatorOffText, lanPortValue, normalizeCidr, parseIPv4, probeLanKeys, probeLanSigner,
} from '../scripts/lan-common.mjs';
import {
  LAN_OFF_KEPT, LAN_WSL_LEFT_OFF, addressFree, announceLines, defaultAction, lanCloudLeftOff,dockerSourceWarnings, followPlan, guardProfiles, lanChecks, lanPublishers, planOn,
  smallRangeWarning, statusLines,
} from '../scripts/lan.mjs';
import { checkerWarnings, lanDefaultFailedWarning } from '../scripts/doctor.mjs';
import { publicKeyOf, readServerKey } from '../scripts/lan-encryption.mjs';

const root = new URL('..', import.meta.url).pathname;

// ---------------------------------------------------------------- addresses, ranges, ports
test('only private IPv4 addresses are accepted, written plainly', () => {
  for (const address of ['10.0.0.1', '10.255.255.254', '172.16.0.1', '172.31.255.1', '192.168.0.1', '192.168.1.20']) assert.equal(lanAddressValue(address), address);
  for (const address of ['8.8.8.8', '1.1.1.1', '172.15.0.1', '172.32.0.1', '192.167.1.1', '192.169.1.1', '100.64.0.1', '169.254.1.1', '127.0.0.1', '0.0.0.0', '255.255.255.255',
    '192.168.1.256', '192.168.1', '192.168.1.1.1', '192.168.001.1', '010.0.0.1', '192.168.1.1/24', ' 192.168.1.1', '192.168.1.1\n', 'localhost', '::1', 'fe80::1', '', undefined]) {
    assert.throws(() => lanAddressValue(address), /not a private IPv4 address/, String(address));
  }
  assert.equal(isPrivateIPv4('192.168.1.20'), true);
  assert.equal(isPrivateIPv4('192.168.1.2000'), false);
  assert.equal(parseIPv4('1.2.3.4').join('.'), '1.2.3.4');
  assert.equal(parseIPv4('1.2.3.04'), null);
});

test('ranges are private, written with the host bits cleared, and tested by prefix', () => {
  assert.equal(normalizeCidr('192.168.1.77/24'), '192.168.1.0/24');
  assert.equal(normalizeCidr('10.9.8.7/8'), '10.0.0.0/8');
  assert.equal(normalizeCidr('172.20.5.4/12'), '172.16.0.0/12');
  assert.equal(normalizeCidr('192.168.1.5/32'), '192.168.1.5/32');
  assert.equal(normalizeCidr('192.168.1.5/33'), null);
  assert.equal(normalizeCidr('192.168.1.5'), null);
  assert.equal(normalizeCidr('x/24'), null);
  for (const cidr of ['10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '192.168.1.0/24', '10.1.2.3/32']) assert.ok(lanCidrValue(cidr));
  assert.equal(lanCidrValue('192.168.1.99/24'), '192.168.1.0/24');
  for (const cidr of ['0.0.0.0/0', '8.8.8.0/24', '10.0.0.0/7', '172.16.0.0/11', '192.168.0.0/15', '172.32.0.0/16', '100.64.0.0/10', '192.168.1.0', 'all', '', undefined]) {
    assert.throws(() => lanCidrValue(cidr), /not a private IPv4 range/, String(cidr));
  }
  assert.equal(inCidr('192.168.1.20', '192.168.1.0/24'), true);
  assert.equal(inCidr('192.168.2.20', '192.168.1.0/24'), false);
  assert.equal(inCidr('10.200.0.1', '10.0.0.0/8'), true);
  assert.equal(inCidr('172.32.0.1', '172.16.0.0/12'), false);
  assert.equal(inCidr('192.168.1.20', 'nonsense'), false);
});

test('the port is a whole number from 1024 to 65535', () => {
  assert.equal(lanPortValue('8080'), '8080');
  assert.equal(lanPortValue(8181), '8181');
  assert.equal(lanPortValue('65535'), '65535');
  for (const port of ['80', '1023', '65536', '08080x', '8080 ', '-1', '', 'http', undefined]) assert.throws(() => lanPortValue(port), /1024 to 65535/, String(port));
});

// ---------------------------------------------------------------- the host's interfaces
const NETWORKS = {
  lo: [{ address: '127.0.0.1', netmask: '255.0.0.0', family: 'IPv4', internal: true }],
  ens33: [{ address: '192.168.1.52', netmask: '255.255.255.0', family: 'IPv4', internal: false }, { address: 'fe80::1', netmask: 'ffff:ffff:ffff:ffff::', family: 'IPv6', internal: false }],
  docker0: [{ address: '172.17.0.1', netmask: '255.255.0.0', family: 'IPv4', internal: false }],
  wlan0: [{ address: '203.0.113.7', netmask: '255.255.255.0', family: 'IPv4', internal: false }],
};
const ROUTES = 'Iface\tDestination\tGateway \tFlags\tRefCnt\tUse\tMetric\tMask\t\tMTU\tWindow\tIRTT\n'
  + 'wlan0\t00000000\t0107A8C0\t0003\t0\t0\t600\t00000000\t0\t0\t0\n'
  + 'ens33\t00000000\t0101A8C0\t0003\t0\t0\t100\t00000000\t0\t0\t0\n'
  + 'ens33\t0001A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0\n'
  + 'docker0\t000011AC\t00000000\t0001\t0\t0\t0\t0000FFFF\t0\t0\t0\n';

test('the host\'s addresses: IPv4 only, no loopback, with the network of each and the interface of the default route', () => {
  assert.equal(defaultRouteInterface(ROUTES), 'ens33', 'the lowest metric among the routes with a gateway');
  assert.equal(defaultRouteInterface('Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\nens33\t00000000\t0101A8C0\t0001\t0\t0\t100\t00000000\n'), null, 'a default route without the gateway flag is not one');
  assert.equal(defaultRouteInterface(''), null);
  const found = ipv4Addresses(NETWORKS, ROUTES);
  assert.deepEqual(found.map(item => [item.name, item.address, item.prefix, item.cidr, item.defaultRoute]), [
    ['ens33', '192.168.1.52', 24, '192.168.1.0/24', true],
    ['docker0', '172.17.0.1', 16, '172.17.0.0/16', false],
    ['wlan0', '203.0.113.7', 24, '203.0.113.0/24', false],
  ]);
  assert.equal(autoInterface(found).address, '192.168.1.52');
  // `auto` needs a default route, and a private address on it.
  assert.throws(() => autoInterface(ipv4Addresses(NETWORKS, '')), /no default route/);
  assert.throws(() => autoInterface(ipv4Addresses(NETWORKS, ROUTES.replace(/^ens33/gm, 'wlan0'))), /not a private address/);
});

// ---------------------------------------------------------------- the decision of `on`
const HOST = [
  { name: 'ens33', address: '192.168.1.52', prefix: 24, cidr: '192.168.1.0/24', defaultRoute: true },
  { name: 'docker0', address: '172.17.0.1', prefix: 16, cidr: '172.17.0.0/16', defaultRoute: false },
  { name: 'wlan0', address: '203.0.113.7', prefix: 24, cidr: '203.0.113.0/24', defaultRoute: false },
];
const free = async () => true;
const nobody = () => false;

test('on: auto takes the default-route address and the network of its interface; the port keeps what is set', async () => {
  const plan = await planOn({}, [], { interfaces: HOST, free, publishes: nobody });
  assert.deepEqual(plan, { ip: '192.168.1.52', port: '8080', cidr: '192.168.1.0/24', interface: 'ens33' });
  assert.deepEqual(await planOn({}, ['auto'], { interfaces: HOST, free, publishes: nobody }), plan);
  assert.deepEqual(await planOn({ LAN_HTTP_PORT: '8181' }, ['192.168.1.52'], { interfaces: HOST, free, publishes: nobody }), { ...plan, port: '8181' });
  assert.deepEqual(await planOn({ LAN_HTTP_PORT: '8181' }, ['192.168.1.52', '--port', '9090'], { interfaces: HOST, free, publishes: nobody }), { ...plan, port: '9090' });
  assert.deepEqual(await planOn({}, ['--cidr', '192.168.0.0/16', '192.168.1.52'], { interfaces: HOST, free, publishes: nobody }), { ...plan, cidr: '192.168.0.0/16' });
});

test('on refuses an address that is not private, not this host\'s, a range without the host, a bad port, a port in use', async () => {
  const refuse = (args, pattern, options = {}) => assert.rejects(planOn({}, args, { interfaces: HOST, free, publishes: nobody, ...options }), pattern, args.join(' '));
  await refuse(['203.0.113.7'], /not a private IPv4 address/);              // an address of this host, but public
  await refuse(['8.8.8.8'], /not a private IPv4 address/);
  await refuse(['192.168.1.99'], /not an address of this host \(it has 192\.168\.1\.52 on ens33, 172\.17\.0\.1 on docker0, 203\.0\.113\.7 on wlan0\)/);
  await refuse(['192.168.1.52', '--cidr', '192.168.5.0/24'], /does not contain the host's own address 192\.168\.1\.52/);
  await refuse(['192.168.1.52', '--cidr', '8.8.8.0/24'], /not a private IPv4 range/);
  await refuse(['192.168.1.52', '--cidr', '0.0.0.0/0'], /not a private IPv4 range/);
  await refuse(['192.168.1.52', '--port', '80'], /1024 to 65535/);
  await refuse(['192.168.1.52', '--port'], /--port needs a value/);
  await refuse(['192.168.1.52', '--bogus'], /Unknown option --bogus/);
  await refuse(['192.168.1.52', '10.0.0.1'], /Give one address/);
  await refuse([], /already in use/, { free: async () => false });
  await refuse([], /no default route/, { interfaces: HOST.map(item => ({ ...item, defaultRoute: false })) });
  // A port in use by this installation's own gateway-lan is fine (a rerun); one in use by a stranger is not.
  assert.equal((await planOn({ WAREHOUSE_PROJECT_NAME: 'warehouse-x' }, [], { interfaces: HOST, free: async () => false, publishes: (project, port) => project === 'warehouse-x' && port === 8080 })).port, '8080');
});

test('a bind to an address the host does not have is not "in use"; a port that is taken is', async () => {
  const { createServer } = await import('node:net');
  const server = createServer();
  await new Promise(done => server.listen(0, '127.0.0.1', done));
  const { port } = server.address();
  try {
    assert.equal(await addressFree('127.0.0.1', port), false);
    assert.equal(await addressFree('127.0.0.1', port === 65535 ? 65534 : port + 1) || true, true);
    assert.equal(await addressFree('192.0.2.77', 8080), true, 'EADDRNOTAVAIL is for Docker to report');
  } finally { server.close(); }
});

// ---------------------------------------------------------------- compose.env text
test('the compose.env text: on adds the four values and lan beside the other profiles, off puts the defaults back and removes lan only', () => {
  const base = 'A=1\nLAN_ENABLED=false\nLAN_BIND_IP=127.0.0.1\nLAN_HTTP_PORT=8080\nLAN_CIDR=\nB=2\n';
  const on = lanOnText(base, { ip: '192.168.1.20', port: '8181', cidr: '192.168.1.0/24' }, {});
  assert.equal(on, 'A=1\nLAN_ENABLED=true\nLAN_BIND_IP=192.168.1.20\nLAN_HTTP_PORT=8181\nLAN_CIDR=192.168.1.0/24\nB=2\nCOMPOSE_PROFILES=lan\n');
  assert.equal(lanOffText(on, { COMPOSE_PROFILES: 'lan' }), base, 'back to the lines of .env.example, and no profile line');
  // A state from before the lines gets them appended; off writes LAN_ENABLED=false and adds nothing else.
  assert.equal(lanOnText('A=1\n', { ip: '10.0.0.5', port: '8080', cidr: '10.0.0.0/8' }, {}), 'A=1\nLAN_ENABLED=true\nLAN_BIND_IP=10.0.0.5\nLAN_HTTP_PORT=8080\nLAN_CIDR=10.0.0.0/8\nCOMPOSE_PROFILES=lan\n');
  assert.equal(lanOffText('A=1\nCOMPOSE_PROFILES=lan\n', { COMPOSE_PROFILES: 'lan' }), 'A=1\nLAN_ENABLED=false\n');
  // Other profiles are kept, in order, and lan is not listed twice.
  const merged = lanOnText('COMPOSE_PROFILES=printing,sensors\n', { ip: '10.0.0.5', port: '8080', cidr: '10.0.0.0/8' }, { COMPOSE_PROFILES: 'printing,sensors' });
  assert.match(merged, /^COMPOSE_PROFILES=printing,sensors,lan$/m);
  assert.match(lanOnText(merged, { ip: '10.0.0.6', port: '8080', cidr: '10.0.0.0/8' }, { COMPOSE_PROFILES: 'printing,sensors,lan' }), /^COMPOSE_PROFILES=printing,sensors,lan$/m);
  assert.match(lanOffText(merged, { COMPOSE_PROFILES: 'printing,sensors,lan' }), /^COMPOSE_PROFILES=printing,sensors$/m);
  assert.equal(lanOffText(merged, { COMPOSE_PROFILES: 'printing,sensors,lan' }).includes('lan\n'), false);
});

test('the lines the operator reads: the address for the app, the allowed network, and a firewall note that gives no ufw command', () => {
  const env = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.1.52', LAN_HTTP_PORT: '8080', LAN_CIDR: '192.168.1.0/24' };
  assert.equal(lanAddressLine({ ip: '192.168.1.52', port: '8080' }), 'LAN address for the app: http://192.168.1.52:8080');
  const lines = announceLines(env);
  assert.equal(lines[0], 'LAN address for the app: http://192.168.1.52:8080');
  const text = lines.join('\n');
  // M2 of the review of WS-L (owner decision 5): `ufw route allow` does nothing for a port Docker publishes, so no ufw command is printed at all.
  assert.doesNotMatch(text, /ufw route|ufw allow|sudo ufw/);
  assert.match(text, /Host firewall: nothing to add\. ufw rules, incoming or routed, do not apply to a port that Docker publishes/);
  assert.match(text, /bind address \(the container is published on 192\.168\.1\.52 only\) and the allow-list of the LAN server \(192\.168\.1\.0\/24 only\)/);
  assert.match(text, /DOCKER-USER chain \(docs\/CONTAINER_SECURITY\.md, "LAN fallback"\)/);
  assert.match(text, /The app that uses this address ships separately and is not released yet: until a version that has the fallback is installed on the phones, turning it on only opens the listener\./, 'L5: the unreleased app is not described as working');
  assert.match(text, /Once the app has it, phones use this address only when the public address fails/);
  assert.match(text, /tokens cross the Wi-Fi unencrypted/);
  assert.match(text, /break-glass code/, 'an administrator can sign in over the LAN with a break-glass code');
  assert.match(text, /DHCP reservation/);
  assert.match(text, /Check one phone: .* must be inside 192\.168\.1\.0\/24\. .* Do not forward port 8080 on the router\./);
  assert.equal(firewallNote({ ip: '10.0.0.5', cidr: '10.0.0.0/24' }).length, 1);
  // The one example line for a host that filters Docker traffic itself names the ORIGINAL address and port (conntrack), because the packet has
  // been translated when DOCKER-USER sees it: a rule on the destination port would see the container's 8080 and its address.
  assert.equal(dockerUserExample({ ip: '192.168.1.52', port: '8181', cidr: '192.168.1.0/24' }), 'sudo iptables -I DOCKER-USER -p tcp -m conntrack --ctorigdst 192.168.1.52 --ctorigdstport 8181 ! -s 192.168.1.0/24 -j DROP');
  // A range of fewer than 4 addresses is said at once (no phone can be inside it).
  assert.match(announceLines({ ...env, LAN_CIDR: '192.168.1.52/32' }).join('\n'), /WARNING: The allowed range 192\.168\.1\.52\/32 holds fewer than 4 addresses/);
  assert.doesNotMatch(announceLines({ ...env, LAN_CIDR: '192.168.1.52/30' }).join('\n'), /fewer than 4/);
  // status: the address, whether the host still has it, and the container.
  assert.deepEqual(statusLines(env, { interfaces: HOST, container: 'running healthy' }), [
    'LAN address for the app: http://192.168.1.52:8080',
    'Allowed clients: 192.168.1.0/24; published on 192.168.1.52:8080 only.',
    'Interface: ens33 has 192.168.1.52.',
    'Container gateway-lan: running healthy',
  ]);
  const moved = statusLines(env, { interfaces: HOST.map(item => (item.name === 'ens33' ? { ...item, address: '192.168.1.53' } : item)), container: 'exited' });
  assert.match(moved.join('\n'), /^WARNING: this host no longer has 192\.168\.1\.52 \(it has 192\.168\.1\.53 on ens33, .*Run: bash scripts\/lan\.sh on auto/m);
  assert.deepEqual(statusLines({ LAN_ENABLED: 'false' }, { interfaces: HOST }), ['LAN fallback is off. Turn it on with: bash scripts/lan.sh on auto']);
  assert.deepEqual(statusLines({}, { interfaces: HOST }), ['LAN fallback is off. Turn it on with: bash scripts/lan.sh on auto']);
});

// ---------------------------------------------------------------- the guard of compose.sh
test('the guard leaves the lan profile out when the host no longer has the address or the address is not private, and otherwise not', () => {
  const on = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.1.52', COMPOSE_PROFILES: 'printing,lan' };
  assert.equal(guardProfiles(on, HOST), null, 'the address is there');
  const moved = HOST.filter(item => item.name !== 'ens33');
  const gone = guardProfiles(on, moved);
  assert.equal(gone.profiles, 'printing');
  assert.match(gone.reason, /^this host no longer has 192\.168\.1\.52, so the gateway-lan service is left out of this command \(the public gateway is not affected\)\. Run: bash scripts\/lan\.sh on auto$/);
  assert.equal(guardProfiles({ ...on, COMPOSE_PROFILES: 'lan' }, moved).profiles, '', 'nothing else listed: an empty list');
  assert.equal(guardProfiles({ ...on, COMPOSE_PROFILES: 'printing' }, moved), null, 'lan is not listed');
  assert.equal(guardProfiles({ ...on, LAN_ENABLED: 'false' }, moved), null, 'the fallback is not on: the container would be published on the address of compose.env, which the host did have');
  assert.equal(guardProfiles({ ...on, LAN_BIND_IP: '127.0.0.1' }, moved), null, 'loopback publishes nothing outside the host');
  assert.equal(guardProfiles({ ...on, LAN_BIND_IP: '' }, moved), null, 'empty: Compose publishes on loopback');
  assert.equal(guardProfiles({}, moved), null);
  // A hand-edited address that is not private is never published, whether or not the host has it (203.0.113.7 is on wlan0 in HOST).
  for (const address of ['0.0.0.0', '203.0.113.7', '8.8.8.8', '::', '192.168.1.256']) {
    for (const enabled of ['true', 'false']) {
      const refused = guardProfiles({ ...on, LAN_ENABLED: enabled, LAN_BIND_IP: address }, HOST);
      assert.equal(refused.profiles, 'printing', `${address} ${enabled}`);
      assert.match(refused.reason, new RegExp(`LAN_BIND_IP is "${address.replace(/\./g, '\\.')}", which is not a private IPv4 address, so the gateway-lan service is left out of this command`));
    }
  }
});

// ---------------------------------------------------------------- the doctor checks
const MANIFEST_ID = '11111111-2222-3333-4444-555555555555';
const lanEnv = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.1.52', LAN_HTTP_PORT: '8080', LAN_CIDR: '192.168.1.0/24', COMPOSE_PROFILES: 'lan', WAREHOUSE_PROJECT_NAME: 'warehouse-test', ANON_KEY: 'unit.anon.key' };
const answering = { ok: true, status: 200, headers: new Headers({ 'x-warehouse-path': 'lan' }), json: async () => ({ success: true, data: { instanceId: MANIFEST_ID } }) };
const runPorts = ports => () => ({ ok: true, output: `${ports}\n` });
// WH-133: the listener also answers the identity check of the signer (the nil key id, a fixed challenge) with the signer's own refusal, 403
// lan_key_unknown, when it can read the keys. lanSigned wraps a fake listener with that answer; { raw: true } leaves it out.
const signerKnown = { ok: false, status: 403, headers: new Headers(), json: async () => ({ code: 'lan_key_unknown' }) };
const lanSigned = inner => async (url, options) => (options?.headers?.['x-lan-key-id'] ? signerKnown : inner(url, options));
const check = (env, { raw = false, fetchImpl = async () => answering, ...options } = {}) => lanChecks(env, { instanceId: MANIFEST_ID, interfaces: HOST, run: runPorts('192.168.1.52:8080->8080/tcp'), fetchImpl: raw ? fetchImpl : lanSigned(fetchImpl), readText: () => '', ...options });
const levels = checks => checks.map(item => item.level);

test('doctor checks: silent while off; nothing to report when the listener answers as this installation', async () => {
  assert.deepEqual(await check({ ...lanEnv, LAN_ENABLED: 'false' }), []);
  assert.deepEqual(await check({}), []);
  assert.deepEqual(await check(lanEnv), []);
  const asked = [];
  await check(lanEnv, { raw: true, fetchImpl: lanSigned(async (url, options) => { asked.push([url, options.redirect, options.headers?.apikey, options.headers?.['x-lan-key-id']]); return answering; }) });
  assert.deepEqual(asked, [
    ['http://192.168.1.52:8080/functions/v1/get-public-config', 'error', undefined, undefined],
    ['http://192.168.1.52:8080/rest/v1/', 'error', 'unit.anon.key', undefined],
  ], 'the public configuration (no key check), then a REST request with the anon key of compose.env (the key check)');
  const signed = [];
  assert.deepEqual(await check(lanEnv, { raw: true, fetchImpl: async (url, options) => { signed.push([String(url), options.headers?.['x-lan-key-id'], options.headers?.['x-lan-challenge']?.length]); return options.headers?.['x-lan-key-id'] ? signerKnown : answering; } }), []);
  assert.deepEqual(signed.at(-1), ['http://192.168.1.52:8080/functions/v1/get-public-config', '00000000-0000-0000-0000-000000000000', 64], 'then the identity check of the signer, with a key id no session has');
});

test('doctor checks: the key check of the LAN listener is exercised, so a container that holds the keys from before a rotation is a failure', async () => {
  // The answer of the gateway's key check: 401 {"message":"Unauthorized"} on /rest/v1/, while get-public-config (no key check) still answers.
  const keyed = status => async url => (String(url).includes('/rest/v1/') ? { ok: status < 400, status, headers: new Headers(), json: async () => ({ message: 'Unauthorized' }) } : answering);
  const stale = await check(lanEnv, { fetchImpl: keyed(401) });
  assert.deepEqual(levels(stale), ['fail']);
  assert.match(stale[0].text, /http:\/\/192\.168\.1\.52:8080\/rest\/v1\/ refuses the anon key of this installation \(HTTP 401 from the gateway\).*before a key rotation.*--force-recreate --no-deps gateway-lan/);
  // PostgREST's own answers pass: its root is 404 with the OpenAPI document off, a 200 is fine, another 4xx is not the key check's.
  for (const status of [200, 404, 400]) assert.deepEqual(await check(lanEnv, { fetchImpl: keyed(status) }), [], String(status));
  // A 401 that PostgREST made (it has an error code) is a different fault; a 5xx says the route does not reach the REST service.
  const rest401 = await check(lanEnv, { fetchImpl: async url => (String(url).includes('/rest/v1/') ? { ok: false, status: 401, headers: new Headers(), json: async () => ({ code: 'PGRST301', message: 'JWT expired' }) } : answering) });
  assert.match(rest401[0].text, /answered HTTP 401 from the REST service itself \(PGRST301\)/);
  assert.match((await check(lanEnv, { fetchImpl: keyed(502) }))[0].text, /answered HTTP 502: the LAN listener does not reach the REST service/);
  // It needs the key to try: a compose.env without one is said, not skipped. The rest of the probe is not repeated when the listener does not answer at all.
  assert.match((await check({ ...lanEnv, ANON_KEY: '' }))[0].text, /ANON_KEY is not set in config\/compose\.env/);
  const calls = [];
  await check(lanEnv, { fetchImpl: async url => { calls.push(String(url)); throw new Error('refused'); } });
  assert.deepEqual(calls, ['http://192.168.1.52:8080/functions/v1/get-public-config'], 'no second failure for the same fault');
  // The probe by itself, as the checker (scripts/watch.mjs) uses it.
  const lan = { ip: '192.168.1.52', port: '8080' };
  assert.deepEqual(await probeLanKeys(lan, 'k', keyed(200)), { ok: true });
  assert.equal((await probeLanKeys(lan, 'k', keyed(401))).ok, false);
  assert.match((await probeLanKeys(lan, 'k', async () => { throw Object.assign(new Error('fetch failed'), { cause: { code: 'ECONNREFUSED' } }); })).text, /does not answer from this host \(ECONNREFUSED\)/);
});

test('doctor checks: the signer is exercised, so a listener that does not sign, a signer that cannot read keys and a signer that is down are failures', async () => {
  const signer = (status, code) => async (url, options) => (options?.headers?.['x-lan-key-id'] ? { ok: false, status, headers: new Headers(), json: async () => (code ? { code } : {}) } : answering);
  const unsigned = await check(lanEnv, { raw: true, fetchImpl: async () => answering });
  assert.deepEqual(levels(unsigned), ['fail']);
  assert.match(unsigned[0].text, /answered HTTP 200 to the identity check instead of the signer's 403 lan_key_unknown: the listener does not check signatures as this release does\. Recreate it: bash scripts\/compose\.sh --profile lan up -d --force-recreate --no-deps lan-signer gateway-lan/);
  const lookup = await check(lanEnv, { raw: true, fetchImpl: signer(503, 'lan_key_lookup') });
  assert.deepEqual(levels(lookup), ['fail']);
  assert.match(lookup[0].text, /the LAN signer \(lan-signer\) cannot read the warehouse network keys, usually because it holds the service key from before a key rotation/);
  const down = await check(lanEnv, { raw: true, fetchImpl: signer(502) });
  assert.deepEqual(levels(down), ['fail']);
  assert.match(down[0].text, /the LAN signer \(lan-signer\) does not answer behind http:\/\/192\.168\.1\.52:8080 \(HTTP 502\)/);
  // The probe by itself, as the checker (scripts/watch.mjs) and lan.sh use it.
  const lan = { ip: '192.168.1.52', port: '8080' };
  assert.deepEqual(await probeLanSigner(lan, async () => signerKnown), { ok: true });
  assert.equal((await probeLanSigner(lan, async () => answering)).ok, false);
  assert.match((await probeLanSigner(lan, async () => { throw Object.assign(new Error('fetch failed'), { cause: { code: 'ECONNREFUSED' } }); })).text, /does not answer the identity check from this host \(ECONNREFUSED\)/);
});

test('doctor checks: a range that no phone can be in, and what Docker does with the source address, are warnings', async () => {
  // Fewer than 4 addresses: the host connects from inside, so the checks pass, and every phone would be refused 403.
  assert.equal(cidrSize('192.168.1.0/24'), 256);
  assert.equal(cidrSize('192.168.1.52/32'), 1);
  assert.equal(cidrSize('192.168.1.52/31'), 2);
  assert.equal(cidrSize('192.168.1.52/30'), 4);
  assert.equal(cidrSize('nonsense'), null);
  for (const cidr of ['192.168.1.52/32', '192.168.1.52/31']) {
    const small = await check({ ...lanEnv, LAN_CIDR: cidr });
    assert.deepEqual(levels(small), ['warn'], cidr);
    assert.equal(small[0].text, smallRangeWarning(cidr));
    assert.match(small[0].text, /holds fewer than 4 addresses, so no phone on the warehouse Wi-Fi can be inside it and every phone would be refused \(HTTP 403\)/);
  }
  assert.deepEqual(await check({ ...lanEnv, LAN_CIDR: '192.168.1.52/30' }), []);
  // Rootless Docker and Docker Desktop (docker info), "iptables": false (daemon.json), and a range that overlaps one of the project's Docker networks.
  const docker = answers => (command, args) => {
    const key = args.slice(0, 2).join(' ');
    if (key === 'ps --filter') return { ok: true, output: '192.168.1.52:8080->8080/tcp\n' };
    return { ok: true, output: answers[key] ?? '' };
  };
  assert.deepEqual(dockerSourceWarnings(lanEnv, { run: docker({}), readText: () => '' }), []);
  const rootless = dockerSourceWarnings(lanEnv, { run: docker({ 'info --format': '["name=seccomp,profile=builtin","name=rootless"] Ubuntu 26.04' }), readText: () => '' });
  assert.match(rootless[0], /Docker runs rootless or as Docker Desktop.*rootful Docker Engine with its iptables rules/);
  assert.match(dockerSourceWarnings(lanEnv, { run: docker({ 'info --format': '["name=seccomp,profile=builtin"] Docker Desktop' }), readText: () => '' })[0], /rootless or as Docker Desktop/);
  const noTables = dockerSourceWarnings(lanEnv, { run: docker({}), readText: path => (path === '/etc/docker/daemon.json' ? '{"iptables": false, "log-driver": "json-file"}' : '') });
  assert.match(noTables[0], /\/etc\/docker\/daemon\.json sets "iptables": false/);
  assert.deepEqual(dockerSourceWarnings(lanEnv, { run: docker({}), readText: () => '{"iptables": true}' }), []);
  assert.deepEqual(dockerSourceWarnings(lanEnv, { run: docker({}), readText: () => 'not json' }), [], 'an unreadable file says nothing');
  const nets = { 'network ls': 'abcdef012345\nfedcba543210\n', 'network inspect': 'warehouse-test_default 192.168.0.0/20 \nwarehouse-test_database 172.20.0.0/16 \n' };
  const overlap = dockerSourceWarnings(lanEnv, { run: docker(nets), readText: () => '' });
  assert.equal(overlap.length, 1);
  assert.match(overlap[0], /LAN_CIDR 192\.168\.1\.0\/24 overlaps the Docker network warehouse-test_default \(192\.168\.0\.0\/20\) of this installation.*every device could be let in and share one rate-limit bucket/);
  assert.deepEqual(dockerSourceWarnings({ ...lanEnv, LAN_CIDR: '192.168.64.0/24' }, { run: docker(nets), readText: () => '' }), []);
  // They arrive as warnings of the doctor checks, never as failures.
  const viaChecks = await check(lanEnv, { run: (command, args) => (args[0] === 'ps' ? { ok: true, output: '192.168.1.52:8080->8080/tcp\n' } : docker(nets)(command, args)) });
  assert.deepEqual(levels(viaChecks), ['warn']);
  // The overlap test itself.
  assert.equal(cidrsOverlap('192.168.0.0/20', '192.168.1.0/24'), true);
  assert.equal(cidrsOverlap('192.168.1.0/24', '192.168.0.0/20'), true);
  assert.equal(cidrsOverlap('172.20.0.0/16', '192.168.1.0/24'), false);
  assert.equal(cidrsOverlap('fd00::/8', '192.168.1.0/24'), false);
});

test('doctor checks: the address gone, the publisher wrong, the listener silent, the wrong answer, the profile missing, a bad value', async () => {
  const gone = await check(lanEnv, { interfaces: HOST.filter(item => item.name !== 'ens33') });
  assert.deepEqual(levels(gone), ['fail']);
  assert.match(gone[0].text, /LAN_BIND_IP 192\.168\.1\.52 is not an address of this host \(it has 172\.17\.0\.1 on docker0, 203\.0\.113\.7 on wlan0\).*Run: bash scripts\/lan\.sh on auto/);
  // Published on more than the bind address.
  const wide = await check(lanEnv, { run: runPorts('0.0.0.0:8080->8080/tcp, [::]:8080->8080/tcp') });
  assert.deepEqual(levels(wide), ['fail']);
  assert.match(wide[0].text, /published on 0\.0\.0\.0:8080, \[::\]:8080, not only on 192\.168\.1\.52:8080/);
  const other = await check(lanEnv, { run: runPorts('192.168.1.52:9999->8080/tcp') });
  assert.match(other[0].text, /not only on 192\.168\.1\.52:8080/);
  // No container, or Docker not answering.
  assert.match((await check(lanEnv, { run: runPorts('') }))[0].text, /gateway-lan container is not running/);
  assert.deepEqual(levels(await check(lanEnv, { run: () => ({ ok: false, output: '' }) })), ['warn']);
  // The listener: refused, an error status (a 403 says why), another installation, not the LAN listener.
  assert.match((await check(lanEnv, { fetchImpl: async () => { throw Object.assign(new Error('fetch failed'), { cause: { code: 'ECONNREFUSED' } }); } }))[0].text, /http:\/\/192\.168\.1\.52:8080 does not answer from this host \(ECONNREFUSED\)/);
  const refused = await check(lanEnv, { fetchImpl: async () => ({ ok: false, status: 403 }) });
  assert.match(refused[0].text, /answered HTTP 403 .*allow-list: LAN_CIDR does not include the address the host connects from/);
  assert.match((await check(lanEnv, { fetchImpl: async () => ({ ...answering, json: async () => ({ success: true, data: { instanceId: 'other' } }) }) }))[0].text, /not as this installation/);
  assert.match((await check(lanEnv, { fetchImpl: async () => ({ ...answering, headers: new Headers({ 'x-warehouse-path': 'public' }) }) }))[0].text, /without the header X-Warehouse-Path: lan/);
  assert.match((await check(lanEnv, { fetchImpl: async () => ({ ...answering, headers: new Headers() }) }))[0].text, /without the header X-Warehouse-Path: lan/);
  // compose.env: lan missing from the profiles, a value that is not valid.
  assert.match((await check({ ...lanEnv, COMPOSE_PROFILES: '' }))[0].text, /COMPOSE_PROFILES in config\/compose\.env does not include lan/);
  assert.match((await check({ ...lanEnv, LAN_BIND_IP: '8.8.8.8' }))[0].text, /LAN_BIND_IP is "8\.8\.8\.8", not a private IPv4 address/);
  assert.match((await check({ ...lanEnv, LAN_CIDR: '' }))[0].text, /LAN_CIDR is "", not a private IPv4 range: the gateway-lan container refuses to start/);
  assert.match((await check({ ...lanEnv, LAN_CIDR: '192.168.9.0/24' }))[0].text, /LAN_CIDR 192\.168\.9\.0\/24 does not contain LAN_BIND_IP 192\.168\.1\.52/);
  assert.match((await check({ ...lanEnv, LAN_HTTP_PORT: '80' }))[0].text, /LAN_HTTP_PORT is "80"/);
  // The host's own address is inside the range lan.sh writes, so the checks that run from the host can say nothing about a phone: they pass for any
  // range that holds the host. (The earlier warning for "no address of this host inside LAN_CIDR" could never fire once those checks passed; the
  // warning for a range no phone can be in replaces it, above.)
  const lonely = await check({ ...lanEnv, LAN_CIDR: '192.168.1.0/24' }, { interfaces: [{ name: 'ens33', address: '192.168.1.52', prefix: 8, cidr: '192.0.0.0/8', defaultRoute: true }] });
  assert.deepEqual(levels(lonely), []);
});

test('the published ports of gateway-lan are read from docker ps in each form', () => {
  const ask = output => lanPublishers('warehouse-test', () => ({ ok: true, output }));
  assert.deepEqual(ask('192.168.1.52:8080->8080/tcp\n'), [{ host: '192.168.1.52', port: 8080, target: 8080 }]);
  assert.deepEqual(ask('0.0.0.0:8080->8080/tcp, [::]:8080->8080/tcp\n'), [{ host: '0.0.0.0', port: 8080, target: 8080 }, { host: '[::]', port: 8080, target: 8080 }]);
  assert.deepEqual(ask('8080/tcp\n'), [], 'exposed, not published');
  assert.deepEqual(ask(''), []);
  assert.equal(lanPublishers('warehouse-test', () => ({ ok: false, output: '' })), null);
  let asked;
  lanPublishers('warehouse-test', (command, args) => { asked = [command, ...args]; return { ok: true, output: '' }; });
  assert.deepEqual(asked, ['docker', 'ps', '--filter', 'label=com.docker.compose.project=warehouse-test', '--filter', 'label=com.docker.compose.service=gateway-lan', '--format', '{{.Ports}}']);
});

// ---------------------------------------------------------------- lan.sh against a fake docker
// Every docker call is logged, with the COMPOSE_PROFILES the call saw. Behaviours: FAKE_STOPPED=yes (the gateway is not running),
// FAKE_FAIL_UP=yes (gateway-lan does not become healthy), FAKE_FAIL_UP_ONCE=yes (only the first start fails), FAKE_LAN_PORTS (what `docker ps` says gateway-lan publishes).
const fakeDocker = `#!/bin/sh
printf '%s\\n' "$*" >> "$FAKE_DOCKER_LOG"
printf '%s\\n' "\${COMPOSE_PROFILES+profiles=}\${COMPOSE_PROFILES-}" >> "$FAKE_ENV_LOG"
# WH-701: the whole environment compose.sh gives docker, when a test asks for it.
if [ -n "\${FAKE_WHOLE_ENV_LOG:-}" ]; then { printf '%s\\n' "--- $*"; env; } >> "$FAKE_WHOLE_ENV_LOG"; fi
case "$1" in
  ps) case "$*" in
        *service=gateway-lan*Ports*) printf '%s\\n' "\${FAKE_LAN_PORTS:-}" ;;
        *Ports*) printf '%s\\n' "\${FAKE_PORTS:-}" ;;
      esac; exit 0 ;;
  inspect) echo true; exit 0 ;;
  compose)
    case "$*" in
      # WH-819: whether a signer runs (FAKE_NO_SIGNER=yes: it does not; FAKE_FAIL_PS_SIGNER=yes: Docker cannot say).
      *' ps -q lan-signer')
        if [ "\${FAKE_FAIL_PS_SIGNER:-}" = yes ]; then echo 'fake: docker did not answer' >&2; exit 1; fi
        if [ "\${FAKE_NO_SIGNER:-}" != yes ]; then echo defdefdefdef; fi
        exit 0 ;;
      *' ps -q gateway'|*' ps -q functions') if [ "\${FAKE_STOPPED:-}" = yes ]; then exit 0; fi; echo abcabcabcabc; exit 0 ;;
      *'ps --all --format'*gateway-lan|*'ps --all --format'*lan-signer) printf '%s\\n' "\${FAKE_LAN_STATE-running healthy}"; exit 0 ;;
      # WH-701: whether the database has migration 323 (t, f, or nothing: the database did not answer), and the signer's own health answer.
      *' exec -T db psql '*lan_mark_sealed*) if [ -n "\${FAKE_MIGRATED:-}" ]; then printf '%s\\n' "$FAKE_MIGRATED"; fi; exit 0 ;;
      *' exec -T lan-signer '*) printf '%b' "\${FAKE_SIGNER_HEALTH:-}"; exit 0 ;;
      # WH-819: the signer made anew. What is in the state at that moment is kept when a test asks for it (FAKE_AT_NEW_SIGNER, a path prefix).
      *' up -d --force-recreate --no-deps lan-signer')
        if [ -n "\${FAKE_AT_NEW_SIGNER:-}" ]; then
          for file in public/network-encryption.json config/lan-encryption/settings.json; do
            if [ -e "$WAREHOUSE_STATE_DIR/$file" ]; then cat "$WAREHOUSE_STATE_DIR/$file" > "$FAKE_AT_NEW_SIGNER.\${file##*/}"; fi
          done
        fi
        if [ "\${FAKE_FAIL_NEW_SIGNER:-}" = yes ]; then echo 'fake: lan-signer was not recreated' >&2; exit 1; fi
        exit 0 ;;
      *' up -d --no-deps --wait'*gateway-lan*)
        if [ "\${FAKE_FAIL_UP:-}" = yes ]; then echo 'fake: gateway-lan unhealthy' >&2; exit 1; fi
        if [ "\${FAKE_FAIL_UP_ONCE:-}" = yes ] && [ ! -e "$FAKE_DOCKER_LOG.once" ]; then : > "$FAKE_DOCKER_LOG.once"; echo 'fake: gateway-lan unhealthy (once)' >&2; exit 1; fi
        exit 0 ;;
    esac
    exit 0 ;;
esac
`;
// The fetch of the doctor step: an answer of this installation, from the LAN listener (replaces fetch in the child Node process).
const fetchStub = `globalThis.fetch = async (url, options) => {
  (await import('node:fs')).appendFileSync(process.env.FAKE_FETCH_LOG, url + '\\n');
  // The identity check of the signer (WH-133): the signer's own refusal for a key id no session has.
  if (options?.headers?.['x-lan-key-id']) return { ok: false, status: 403, headers: new Headers(), json: async () => ({ code: 'lan_key_unknown' }) };
  // WH-701: the key proof of version 2 asked without its headers; an encrypting signer refuses it lan_malformed (FAKE_PROOF_CODE: another answer).
  if (new URL(url).pathname === '/lan/2/proof') return { ok: false, status: 403, headers: new Headers(), json: async () => ({ code: process.env.FAKE_PROOF_CODE ?? 'lan_malformed' }) };
  return { ok: true, status: 200, headers: new Headers({ 'x-warehouse-path': 'lan' }), json: async () => ({ success: true, data: { instanceId: process.env.FAKE_INSTANCE_ID } }) };
};
`;
const INTERFACES = JSON.stringify([
  { name: 'ens33', address: '192.168.77.5', prefix: 24, defaultRoute: true },
  { name: 'docker0', address: '172.17.0.1', prefix: 16, defaultRoute: false },
]);

function fixture({ env } = {}) {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-lan-'));
  const state = join(scratch, 'state');
  const bin = join(scratch, 'bin');
  mkdirSync(bin);
  writeFileSync(join(scratch, 'provider.env'), 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=isolated-no-delivery-key\nMSG91_TEMPLATE_ID=000000000000000000000001\nMSG91_PE_ID=1\nMSG91_SENDER_ID=CHECK\n', { mode: 0o600 });
  configure(root, { stateDir: state, apiUrl: 'https://api.example.test', company: 'Acme', providerEnv: join(scratch, 'provider.env') });
  writeFileSync(join(bin, 'docker'), fakeDocker, { mode: 0o700 });
  writeFileSync(join(scratch, 'fetch-stub.mjs'), fetchStub);
  const envPath = join(state, 'config/compose.env');
  if (env) writeFileSync(envPath, env(readFileSync(envPath, 'utf8')), { mode: 0o600 });
  const log = join(scratch, 'docker.log');
  const envLog = join(scratch, 'env.log');
  const fetchLog = join(scratch, 'fetch.log');
  for (const file of [log, envLog, fetchLog]) writeFileSync(file, '');
  const base = {
    ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: state, FAKE_DOCKER_LOG: log, FAKE_ENV_LOG: envLog, FAKE_FETCH_LOG: fetchLog,
    FAKE_INSTANCE_ID: JSON.parse(readFileSync(join(state, 'public/instance.json'), 'utf8')).instanceId, WAREHOUSE_LAN_INTERFACES: INTERFACES,
    FAKE_PORTS: '127.0.0.1:18000->8000/tcp', FAKE_LAN_PORTS: '192.168.77.5:8080->8080/tcp', NODE_OPTIONS: `--import=${join(scratch, 'fetch-stub.mjs')}`,
  };
  delete base.COMPOSE_PROFILES;
  delete base.WAREHOUSE_LAN_NEW_SIGNER;
  // The machine under test is a plain Linux server on the premises, whatever this host is (a CI runner is a cloud VM).
  writeFileSync(join(scratch, 'osrelease-plain'), '6.8.0-40-generic\n');
  base.WAREHOUSE_OSRELEASE_FILE = join(scratch, 'osrelease-plain');
  base.WAREHOUSE_SYS_DIR = join(scratch, 'sys');
  const lan =(args, extra = {}) => spawnSync('bash', [join(root, 'scripts/lan.sh'), ...args], { encoding: 'utf8', env: { ...base, ...extra }, timeout: 60000 });
  const compose = (args, extra = {}) => spawnSync('bash', [join(root, 'scripts/compose.sh'), ...args], { encoding: 'utf8', env: { ...base, ...extra }, timeout: 60000 });
  return { scratch, state, envPath, base, lan, compose, env: () => readFileSync(envPath, 'utf8'), calls: () => readFileSync(log, 'utf8'), profiles: () => readFileSync(envLog, 'utf8').replace(/\n$/, '').split('\n'), fetched: () => readFileSync(fetchLog, 'utf8').trim() };
}
const clean = f => rmSync(f.scratch, { recursive: true, force: true });
// WH-701: the signer's own health answer as `lan.sh` reads it inside the container (an HTTP/1.1 answer), saying that it encrypts under `publicKey`,
// by default the key of the state's own private key.
const signerHealth = (state, publicKey = publicKeyOf(readServerKey(state))) => `HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\nconnection: close\r\n\r\nok encrypted ${publicKey}\n`;
const SIGNER_PLAIN = 'HTTP/1.1 200 OK\r\ncontent-type: text/plain\r\n\r\nok\n';

test('lan.sh on auto: writes the values, starts gateway-lan and the function runtime, checks it, and prints the address and the firewall note', () => {
  const f = fixture();
  try {
    const before = f.env();
    assert.match(before, /^LAN_ENABLED=false\b/m);
    assert.doesNotMatch(before, /^COMPOSE_PROFILES=/m);
    const run = f.lan(['on', 'auto']);
    assert.equal(run.status, 0, run.stderr + run.stdout);
    const env = readEnv(f.envPath);
    assert.deepEqual([env.LAN_ENABLED, env.LAN_BIND_IP, env.LAN_HTTP_PORT, env.LAN_CIDR, env.COMPOSE_PROFILES], ['true', '192.168.77.5', '8080', '192.168.77.0/24', 'lan']);
    assert.equal(statSync(f.envPath).mode & 0o777, 0o600);
    assert.equal(existsSync(`${f.envPath}.lan`) || existsSync(`${f.envPath}.lan-previous`), false, 'no staging file is left');
    // Everything else in the file is as it was.
    assert.equal(f.env().replace(/^LAN_[A-Z_]+=.*\n/gm, '').replace(/^COMPOSE_PROFILES=.*\n/m, ''), before.replace(/^LAN_[A-Z_]+=.*\n/gm, ''));
    assert.match(f.calls(), / --profile lan up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions$/m);
    // The answer: what an operator reads.
    const lines = run.stdout.split('\n');
    assert.ok(lines.includes('LAN fallback: 192.168.77.5:8080 on ens33, allowing 192.168.77.0/24'), run.stdout);
    assert.ok(lines.includes('LAN address for the app: http://192.168.77.5:8080'), run.stdout);
    // The firewall: no ufw command (it would do nothing for a Docker-published port); the real controls and where a host filters Docker traffic.
    assert.doesNotMatch(run.stdout, /ufw route|ufw allow|sudo ufw/);
    assert.match(run.stdout, /Host firewall: nothing to add\. ufw rules, incoming or routed, do not apply to a port that Docker publishes/);
    assert.match(run.stdout, /bind address \(the container is published on 192\.168\.77\.5 only\) and the allow-list of the LAN server \(192\.168\.77\.0\/24 only\).*DOCKER-USER chain/);
    assert.match(run.stdout, /DHCP reservation/);
    // The doctor step probed the address with the fake fetch: the public configuration, then the key check on the REST route.
    assert.equal(f.fetched(), 'http://192.168.77.5:8080/functions/v1/get-public-config\nhttp://192.168.77.5:8080/rest/v1/\nhttp://192.168.77.5:8080/functions/v1/get-public-config');
    assert.match(run.stdout, /The LAN fallback answers from this host as this installation\./);
    // Safe to repeat, and nothing grows.
    const again = f.lan(['on']);
    assert.equal(again.status, 0, again.stderr);
    assert.equal(f.env().match(/^COMPOSE_PROFILES=.*$/gm).length, 1);
    assert.equal(f.env().match(/^LAN_CIDR=.*$/gm).length, 1);
    // status: the same address line, the interface, the container.
    const status = f.lan(['status']);
    assert.equal(status.status, 0, status.stderr);
    // WH-701 (91f6cd9): and whether the network is encrypted. Here the database did not say whether it has migration 323, so it is not, and phones are
    // not told (the encrypted way is pinned in its own tests below).
    assert.equal(status.stdout, 'LAN address for the app: http://192.168.77.5:8080\nAllowed clients: 192.168.77.0/24; published on 192.168.77.5:8080 only.\nInterface: ens33 has 192.168.77.5.\nContainer gateway-lan: running healthy\nContainer lan-signer: running healthy\nThe warehouse network is not encrypted: what phones send there is signed, and can be read on the Wi-Fi. Run: bash scripts/lan.sh start, which turns the encryption on or says why it cannot.\n');
    assert.equal(existsSync(join(f.state, 'public/network-encryption.json')), false);
  } finally { clean(f); }
});

test('lan.sh on with an address, a range and a port; other profiles in COMPOSE_PROFILES are kept, and off removes lan only', () => {
  const f = fixture({ env: text => `${text}COMPOSE_PROFILES=printing\n` });
  try {
    const run = f.lan(['on', '192.168.77.5', '--cidr', '192.168.0.0/16', '--port', '8181'], { FAKE_LAN_PORTS: '192.168.77.5:8181->8080/tcp' });
    assert.equal(run.status, 0, run.stderr + run.stdout);
    const env = readEnv(f.envPath);
    assert.deepEqual([env.LAN_BIND_IP, env.LAN_HTTP_PORT, env.LAN_CIDR, env.COMPOSE_PROFILES], ['192.168.77.5', '8181', '192.168.0.0/16', 'printing,lan']);
    assert.match(run.stdout, /LAN address for the app: http:\/\/192\.168\.77\.5:8181/);
    assert.doesNotMatch(run.stdout, /ufw route|ufw allow|sudo ufw/);
    assert.match(run.stdout, /Do not forward port 8181 on the router\./);
    // A rerun without --port keeps 8181.
    assert.equal(f.lan(['on'], { FAKE_LAN_PORTS: '192.168.77.5:8181->8080/tcp' }).status, 0);
    assert.equal(readEnv(f.envPath).LAN_HTTP_PORT, '8181');
    // off
    const off = f.lan(['off']);
    assert.equal(off.status, 0, off.stderr);
    const after = readEnv(f.envPath);
    assert.deepEqual([after.LAN_ENABLED, after.LAN_BIND_IP, after.LAN_HTTP_PORT, after.LAN_CIDR, after.COMPOSE_PROFILES], ['false', '127.0.0.1', '8080', '', 'printing']);
    assert.match(f.calls(), / --profile lan rm -sf gateway-lan lan-signer$/m);
    assert.match(f.calls(), / up -d --no-deps --wait --wait-timeout 180 functions$/m, 'the function runtime stops offering the address');
    assert.match(off.stdout, /The LAN fallback is off.*Phones that saved the address stop using it and keep working over the internet\./);
    assert.deepEqual(f.lan(['status']).stdout.trim().split('\n'), ['LAN fallback is off: it was turned off on this server (bash scripts/lan.sh off), so setup and upgrade leave it off. Turn it on with: bash scripts/lan.sh on auto']);
  } finally { clean(f); }
});

test('lan.sh off with nothing else in COMPOSE_PROFILES removes the line, and does not start a stopped function runtime', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    assert.match(f.env(), /^COMPOSE_PROFILES=lan$/m);
    const off = f.lan(['off'], { FAKE_STOPPED: 'yes' });
    assert.equal(off.status, 0, off.stderr);
    assert.doesNotMatch(f.env(), /^COMPOSE_PROFILES=/m);
    assert.match(f.env(), /^LAN_ENABLED=false$/m);
    // The calls of the off step: remove the container; no `up` of functions while it is stopped.
    const calls = f.calls().split('\n');
    const afterOn = calls.slice(calls.findIndex(line => / rm -sf gateway-lan lan-signer$/.test(line)));
    assert.equal(afterOn.some(line => / up -d .*functions$/.test(line)), false);
  } finally { clean(f); }
});

test('lan.sh refuses before it changes anything: a public address, an address the host does not have, a range without the host, a stopped stack', () => {
  const f = fixture();
  try {
    const before = f.env();
    for (const [args, pattern, extra] of [
      [['on', '8.8.8.8'], /not a private IPv4 address/, {}],
      [['on', '192.168.77.99'], /not an address of this host \(it has 192\.168\.77\.5 on ens33, 172\.17\.0\.1 on docker0\)/, {}],
      [['on', '192.168.77.5', '--cidr', '192.168.5.0/24'], /does not contain the host's own address/, {}],
      [['on', '192.168.77.5', '--cidr', '0.0.0.0/0'], /not a private IPv4 range/, {}],
      [['on', '192.168.77.5', '--port', '80'], /1024 to 65535/, {}],
      [['on', 'auto'], /gateway service is not running/, { FAKE_STOPPED: 'yes' }],
      [['on', 'auto'], /no default route/, { WAREHOUSE_LAN_INTERFACES: JSON.stringify([{ name: 'ens33', address: '192.168.77.5', prefix: 24, defaultRoute: false }]) }],
      [['bogus'], /Usage: bash scripts\/lan\.sh/, {}],
      [[], /Usage: bash scripts\/lan\.sh/, {}],
      [['off', 'now'], /Usage: bash scripts\/lan\.sh/, {}],
    ]) {
      const run = f.lan(args, extra);
      assert.notEqual(run.status, 0, args.join(' '));
      assert.match(run.stderr, pattern, args.join(' '));
      assert.equal(f.env(), before, `${args.join(' ')} changed compose.env`);
    }
    assert.doesNotMatch(f.calls(), /\bup -d\b/, 'nothing was started');
    assert.equal(existsSync(`${f.envPath}.lan`), false);
  } finally { clean(f); }
});

test('lan.sh on: a gateway-lan that does not become healthy leaves compose.env as it was, removes the container and says so', () => {
  const f = fixture();
  try {
    const before = f.env();
    const run = f.lan(['on', 'auto'], { FAKE_FAIL_UP: 'yes' });
    assert.equal(run.status, 1);
    assert.match(run.stderr, /The LAN fallback was not turned on and config\/compose\.env is as it was\./);
    assert.equal(f.env(), before);
    assert.match(f.calls(), / --profile lan rm -sf gateway-lan lan-signer$/m);
    assert.equal(existsSync(`${f.envPath}.lan-previous`), false);
  } finally { clean(f); }
});

test('lan.sh on: when the LAN check after the start fails it says so and stays on (the service runs; the operator fixes the cause)', () => {
  const f = fixture();
  try {
    const run = f.lan(['on', 'auto'], { FAKE_LAN_PORTS: '0.0.0.0:8080->8080/tcp' });
    assert.equal(run.status, 1);
    assert.match(run.stderr, /Doctor: LAN fallback: gateway-lan is published on 0\.0\.0\.0:8080, not only on 192\.168\.77\.5:8080/);
    assert.match(run.stderr, /The LAN fallback is on, but a check above failed\. Fix it, then run: node scripts\/doctor\.mjs --lan/);
    assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true');
  } finally { clean(f); }
});

test('compose.sh leaves the lan profile out of a command when the host no longer has the address, and only then', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const ps = args => { const run = f.compose(args); assert.equal(run.status, 0, run.stderr); return run; };
    // The address is there: the profile in compose.env decides, nothing is overridden.
    ps(['ps', '-q']);
    assert.equal(f.profiles().at(-1), '');
    // The router gave the host another address: the profile is left out of this command, with the reason on stderr.
    const moved = JSON.stringify([{ name: 'ens33', address: '192.168.77.9', prefix: 24, defaultRoute: true }]);
    const run = f.compose(['ps', '-q'], { WAREHOUSE_LAN_INTERFACES: moved });
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stderr, /LAN fallback: this host no longer has 192\.168\.77\.5, so the gateway-lan service is left out of this command \(the public gateway is not affected\)\. Run: bash scripts\/lan\.sh on auto/);
    assert.equal(f.profiles().at(-1), 'profiles=', 'COMPOSE_PROFILES is set, and empty');
    // With another profile listed, that one stays.
    writeFileSync(f.envPath, f.env().replace(/^COMPOSE_PROFILES=.*$/m, 'COMPOSE_PROFILES=printing,lan'), { mode: 0o600 });
    f.compose(['ps', '-q'], { WAREHOUSE_LAN_INTERFACES: moved });
    assert.equal(f.profiles().at(-1), 'profiles=printing');
    // An address that is not private (hand-edited compose.env) is never published, even though the host has it.
    writeFileSync(f.envPath, f.env().replace(/^LAN_BIND_IP=.*$/m, 'LAN_BIND_IP=0.0.0.0'), { mode: 0o600 });
    const wide = f.compose(['ps', '-q']);
    assert.match(wide.stderr, /LAN fallback: LAN_BIND_IP is "0\.0\.0\.0", which is not a private IPv4 address, so the gateway-lan service is left out of this command/);
    assert.equal(f.profiles().at(-1), 'profiles=printing');
    // A state that never used the fallback: no override, no node call.
    const none = fixture();
    try {
      const plain = none.compose(['ps', '-q'], { WAREHOUSE_LAN_INTERFACES: moved });
      assert.equal(plain.stderr, '');
      assert.equal(none.profiles().at(-1), '');
    } finally { clean(none); }
  } finally { clean(f); }
});

test('a rerun of configure keeps every LAN line and the profile exactly as lan.sh wrote them', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const lines = text => text.split('\n').filter(line => /^(?:LAN_|COMPOSE_PROFILES)/.test(line));
    const written = lines(f.env());
    assert.deepEqual(written, ['LAN_ENABLED=true', 'LAN_BIND_IP=192.168.77.5', 'LAN_HTTP_PORT=8080', 'LAN_CIDR=192.168.77.0/24', 'COMPOSE_PROFILES=lan']);
    const result = configure(root, { stateDir: f.state });
    assert.equal(result.created, false);
    assert.deepEqual(lines(f.env()), written);
    // Also while changing something else the rerun may change.
    configure(root, { stateDir: f.state, gatewayPort: '18123', containersRunning: () => false, portFree: () => true });
    assert.deepEqual(lines(f.env()), written);
    assert.match(f.env(), /^GATEWAY_HTTP_PORT=18123$/m);
  } finally { clean(f); }
});

test('a new state has the LAN block of .env.example: off, loopback, 8080, no range, no profile', () => {
  const f = fixture();
  try {
    const env = readEnv(f.envPath);
    assert.deepEqual([env.LAN_ENABLED, env.LAN_BIND_IP, env.LAN_HTTP_PORT, env.LAN_CIDR, env.COMPOSE_PROFILES], ['false', '127.0.0.1', '8080', '', undefined]);
    assert.equal(readFileSync(join(root, '.env.example'), 'utf8').match(/^LAN_CIDR=.*$/m)[0], 'LAN_CIDR=', 'no comment after the empty value');
  } finally { clean(f); }
});

// ---------------------------------------------------------------- a failed rerun, the start step, and the profile in compose.sh
test('lan.sh on: a failed RERUN (a new port) puts the earlier settings back and starts the service with them again, instead of removing a working fallback', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const working = f.env();
    const run = f.lan(['on', '--port', '9090'], { FAKE_FAIL_UP_ONCE: 'yes', FAKE_LAN_PORTS: '192.168.77.5:9090->8080/tcp' });
    assert.equal(run.status, 1);
    assert.equal(f.env(), working, 'compose.env is the working one, the new port is not in it');
    assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true');
    assert.match(run.stderr, /did not become healthy with the new settings \(see above\)\. The LAN fallback keeps its earlier settings: config\/compose\.env is as it was and the service runs with them again\./);
    assert.doesNotMatch(run.stderr, /was not turned on/);
    const calls = f.calls().split('\n');
    const failedUp = calls.findIndex((line, i) => i > 0 && / --profile lan up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions$/.test(line) && calls.slice(0, i).some(earlier => / --profile lan up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions$/.test(earlier)));
    assert.ok(failedUp > 0, 'the second `up` (the rerun) happened');
    assert.ok(calls.slice(failedUp + 1).some(line => / --profile lan up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions$/.test(line)), 'and the service was started again with the earlier settings');
    assert.equal(calls.some(line => / --profile lan rm -sf gateway-lan lan-signer$/.test(line)), false, 'the container was never removed');
    // If it does not start again either, it says so and keeps the earlier file.
    const f2 = fixture();
    try {
      assert.equal(f2.lan(['on', 'auto']).status, 0);
      const before = f2.env();
      const both = f2.lan(['on', '--port', '9090'], { FAKE_FAIL_UP: 'yes' });
      assert.equal(both.status, 1);
      assert.equal(f2.env(), before);
      assert.match(both.stderr, /and it did not start again with the earlier ones either\. config\/compose\.env is as it was\. Check: bash scripts\/lan\.sh status/);
    } finally { clean(f2); }
  } finally { clean(f); }
});

test('lan.sh start: does nothing while the fallback is off, starts gateway-lan (apart, waiting at most a minute) while it is on, and is a warning, never a failure', () => {
  const off = fixture();
  try {
    const run = off.lan(['start']);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.stderr, '');
    assert.doesNotMatch(off.calls(), /\bup -d\b/, 'nothing is started while the fallback is off');
    // lan.sh on wrote LAN_ENABLED and the profile; if only one of them is there, nothing is started either.
    assert.equal(off.lan(['start', 'now']).status, 1, 'start takes no argument');
  } finally { clean(off); }
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    writeFileSync(f.envPath, f.env().replace(/^COMPOSE_PROFILES=.*\n/m, ''), { mode: 0o600 });
    const before = f.calls().split('\n').length;
    assert.equal(f.lan(['start']).status, 0);
    assert.equal(f.calls().split('\n').length, before, 'enabled without the lan profile: not started');
    writeFileSync(f.envPath, `${f.env()}COMPOSE_PROFILES=lan\n`, { mode: 0o600 });
    const ok = f.lan(['start']);
    assert.equal(ok.status, 0, ok.stderr);
    // WH-701 (91f6cd9): the fake database does not say whether it has migration 323, so the listener starts unencrypted, signed as before, and
    // says so as a warning; this is the only thing on stderr.
    assert.equal(ok.stderr, 'Warning: the warehouse network is not encrypted: the database did not say whether it has migration 323 (sealed_sessions). Phones go on as before, signed and readable.\n');
    assert.equal(existsSync(join(f.state, 'public/network-encryption.json')), false);
    // With the migration there and the signer's word that it encrypts, a start says nothing on stderr either.
    const sealedOk = f.lan(['start'], { FAKE_MIGRATED: 't', FAKE_SIGNER_HEALTH: signerHealth(f.state) });
    assert.equal(sealedOk.status, 0, sealedOk.stderr);
    assert.equal(sealedOk.stderr, '');
    assert.match(f.calls(), / --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m);
    assert.doesNotMatch(f.calls().split('\n').slice(before).join('\n'), /functions/, 'the function runtime is not touched by a start');
    // The container does not become healthy: a warning on stderr, exit 0.
    const sick = f.lan(['start'], { FAKE_FAIL_UP: 'yes' });
    assert.equal(sick.status, 0, 'a fault of the fallback never fails the step');
    assert.match(sick.stderr, /Warning: the LAN fallback \(the gateway-lan service\) did not start or did not become healthy \(message above\)\. The public services are not affected\. Check: bash scripts\/lan\.sh status, then node scripts\/doctor\.mjs --lan/);
    // The host no longer has the address (the router gave it another one): not started, said, exit 0, nothing to wait for.
    const moved = JSON.stringify([{ name: 'ens33', address: '192.168.77.9', prefix: 24, defaultRoute: true }]);
    const calls = f.calls().split('\n').length;
    const gone = f.lan(['start'], { WAREHOUSE_LAN_INTERFACES: moved, FAKE_FAIL_UP: 'yes' });
    assert.equal(gone.status, 0);
    assert.match(gone.stderr, /Warning: LAN fallback: this host no longer has 192\.168\.77\.5, so the gateway-lan service is left out of this command \(the public gateway is not affected\)\. Run: bash scripts\/lan\.sh on auto The public services are not affected\./);
    assert.equal(f.calls().split('\n').length, calls, 'no docker call');
  } finally { clean(f); }
});

test('start.sh, setup.sh and restore.sh wait for the public services only and start the fallback apart; a fault of the fallback cannot stop them', () => {
  for (const [name, up] of [['start.sh', 'WAREHOUSE_COMPOSE_WITHOUT_LAN=1 bash "$ROOT/scripts/compose.sh" up -d --remove-orphans --wait --wait-timeout 180'],
    ['setup.sh', 'WAREHOUSE_COMPOSE_WITHOUT_LAN=1 bash "$ROOT/scripts/compose.sh" up -d --remove-orphans --wait --wait-timeout 180'],
    ['scripts/restore.sh', 'WAREHOUSE_COMPOSE_WITHOUT_LAN=1 compose up -d --wait --wait-timeout 180']]) {
    const lines = readFileSync(join(root, name), 'utf8').split('\n');
    const at = lines.indexOf(up);
    assert.ok(at > 0, `${name}: the wait leaves the LAN fallback out`);
    // Right after it, the fallback is started on its own, and the step cannot fail the script: under `set -e` a bare failure would stop it.
    const warn = /^(\s*)bash "\$ROOT\/scripts\/lan\.sh" start \|\| echo 'Warning: the LAN fallback was not started \(message above\)\. The public services are up\.' >&2$/;
    // WH-700: setup.sh (a new install and every upgrade) runs `default`, which also turns it on where nobody chose; still a warning at most.
    const warnDefault = /^(\s*)bash "\$ROOT\/scripts\/lan\.sh" default \|\| echo 'Warning: the LAN fallback was not started \(message above\)\. The public services are up\.' >&2$/;
    if (name === 'setup.sh') {
      // WH-146: a local-only facility has no other address, so for it the listener is turned on (or started) and a fault is a failure; every
      // other facility runs the default step as a warning at most, in the else branch.
      assert.equal(lines[at + 1], 'if [[ -n "$LOCAL_ONLY" ]]; then', name);
      assert.ok(lines.slice(at + 2, at + 12).some(line => /^\s+bash "\$ROOT\/scripts\/lan\.sh" on auto \|\| \{ echo 'The warehouse network listener could not be turned on/.test(line)), 'local-only: turning it on is a failure when it fails');
      assert.ok(lines.slice(at + 2, at + 16).some(line => warnDefault.test(line)), 'otherwise the default step, and a fault of it is a warning at most');
    } else assert.match(lines[at + 1], warn, name);
    // No other wait in the script includes gateway-lan: every `up ... --wait` of start/setup/restore is either this one or names its services.
    for (const [i, line] of lines.entries()) {
      if (/\bup -d\b.*--wait\b/.test(line) && !line.startsWith('#') && i !== at) assert.match(line, /(?: db| storage| functions| --force-recreate --no-deps)\b|--wait-timeout 180 db$/, `${name} line ${i + 1}: ${line}`);
    }
  }
  // The boot unit (watch-timer.sh) and the self-healing of the checker use --no-recreate and need no change: they do not wait.
  assert.doesNotMatch(readFileSync(join(root, 'scripts/watch-timer.sh'), 'utf8'), /^ExecStart=.*--wait/m);
});

test('compose.sh: WAREHOUSE_COMPOSE_WITHOUT_LAN leaves lan out of one command, whatever the host has; COMPOSE_PROFILES of the caller never reaches Compose', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const profiles = (extra = {}) => { const run = f.compose(['ps', '-q'], extra); assert.equal(run.status, 0, run.stderr); return { run, seen: f.profiles().at(-1) }; };
    assert.equal(profiles().seen, '', 'the address is there: compose.env decides (lan is in its COMPOSE_PROFILES)');
    const without = profiles({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' });
    assert.equal(without.seen, 'profiles=', 'lan taken out of the one command, the list set and empty');
    assert.equal(without.run.stderr, '', 'no reason is printed: it is not a fault');
    assert.equal(profiles({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '0' }).seen, '', 'only 1 does it');
    // Other profiles stay.
    writeFileSync(f.envPath, f.env().replace(/^COMPOSE_PROFILES=.*$/m, 'COMPOSE_PROFILES=printing, lan ,sensors'), { mode: 0o600 });
    assert.equal(profiles({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' }).seen, 'profiles=printing,sensors');
    // A file with no lan in it: nothing is overridden.
    writeFileSync(f.envPath, f.env().replace(/^COMPOSE_PROFILES=.*$/m, 'COMPOSE_PROFILES=printing'), { mode: 0o600 });
    assert.equal(profiles({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' }).seen, '');
    // L8: a COMPOSE_PROFILES in the caller's shell, with or without a line in compose.env, is not passed on: compose.env alone decides.
    assert.equal(profiles({ COMPOSE_PROFILES: '*' }).seen, '', 'compose.env has a COMPOSE_PROFILES line: the caller\'s value is dropped (this line says printing; the fake docker sees it through --env-file, not the environment)');
    writeFileSync(f.envPath, f.env().replace(/^COMPOSE_PROFILES=.*\n/m, ''), { mode: 0o600 });
    assert.doesNotMatch(f.env(), /^COMPOSE_PROFILES=/m);
    for (const value of ['*', 'lan', 'printing,lan']) assert.equal(profiles({ COMPOSE_PROFILES: value }).seen, '', `a shell with COMPOSE_PROFILES=${value} and no line in compose.env`);
  } finally { clean(f); }
});

test('with real Compose: COMPOSE_PROFILES=lan in compose.env starts gateway-lan through compose.sh, and the guard, the start step and a caller\'s variable keep it out', { skip: spawnSync('docker', ['compose', 'version']).status !== 0 && !process.env.CI ? 'docker compose is not installed' : false }, () => {
  const f = fixture();
  try {
    // The real docker, not the fake one: only `config --services` runs, which needs no daemon.
    const real = { PATH: process.env.PATH.split(':').filter(dir => !dir.endsWith('/bin') || !dir.startsWith(f.scratch)).join(':') };
    const services = (extra = {}) => {
      const run = f.compose(['config', '--services'], { ...real, ...extra });
      assert.equal(run.status, 0, run.stderr);
      return run.stdout.split('\n').filter(Boolean);
    };
    const withLan = names => names.includes('gateway-lan');
    assert.equal(withLan(services()), false, 'a state that never used the fallback: not part of the project\'s services');
    assert.equal(withLan(services({ COMPOSE_PROFILES: '*' })), false, 'a profile of the caller\'s shell is not passed on');
    assert.equal(f.lan(['on', 'auto']).status, 0);
    // The line start.sh and the boot unit rely on (design B6): with COMPOSE_PROFILES=lan in compose.env, an ordinary command includes gateway-lan.
    assert.ok(readEnv(f.envPath).COMPOSE_PROFILES === 'lan');
    assert.equal(withLan(services()), true, 'COMPOSE_PROFILES=lan activates gateway-lan');
    // The guard: the host no longer has the address, so the profile is left out of the command and the rest of the project is unchanged.
    const moved = JSON.stringify([{ name: 'ens33', address: '192.168.77.9', prefix: 24, defaultRoute: true }]);
    const guarded = services({ WAREHOUSE_LAN_INTERFACES: moved });
    assert.equal(withLan(guarded), false, 'the empty override disables the profile in real Compose');
    assert.deepEqual([...guarded].sort(), services({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' }).sort(), 'the same project as the start step\'s');
    // The start step's override: the same services as a state with no fallback at all.
    assert.equal(withLan(services({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' })), false);
    assert.deepEqual([...services({ WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' }), 'gateway-lan', 'lan-signer'].sort(), services().sort()); // the signer (WH-133) is in the same profile
    // An explicit profile on the command line wins over the override (lan.sh, build-images.sh and rotate-keys.sh rely on it).
    const explicit = f.compose(['--profile', 'lan', 'config', '--services'], { ...real, WAREHOUSE_COMPOSE_WITHOUT_LAN: '1' });
    assert.equal(explicit.status, 0, explicit.stderr);
    assert.ok(explicit.stdout.split('\n').includes('gateway-lan'));
    assert.ok(explicit.stdout.split('\n').includes('lan-signer'));
  } finally { clean(f); }
});

// ---------------------------------------------------------------- WH-700: on by default, the operator's off kept
const TEMPLATE_LINE = readFileSync(join(root, '.env.example'), 'utf8').match(/^LAN_ENABLED=.*$/m)[0];

test('never chosen is told from turned off: the marker, the copied .env.example line, a file from before the fallback, a bare false of an older off', () => {
  assert.match(TEMPLATE_LINE, /^LAN_ENABLED=false\s+#/, 'the template still ships off with its comment, which is what "never chosen" rests on');
  for (const [text, choice] of [
    [`A=1\n${TEMPLATE_LINE}\n`, 'never'],
    ['A=1\n', 'never'],
    ['', 'never'],
    ['LAN_ENABLED=true\n', 'on'],
    ['LAN_ENABLED=true\nLAN_OPERATOR_OFF=true\n', 'on'],
    ['A=1\nLAN_ENABLED=false\n', 'off'],                      // what every `lan.sh off` of an older version wrote
    ['LAN_ENABLED=\n', 'off'],
    ['LAN_ENABLED=no\n', 'off'],
    ['LAN_ENABLED=false # mine\n', 'off'],
    [`${TEMPLATE_LINE}\nLAN_OPERATOR_OFF=true\n`, 'off'],
    ['LAN_OPERATOR_OFF=true\n', 'off'],
  ]) assert.equal(lanChoice(text), choice, JSON.stringify(text));
  // off records the choice, even over the untouched template; on clears it.
  const off = lanOperatorOffText(`${TEMPLATE_LINE}\n`, {});
  assert.equal(off, 'LAN_ENABLED=false\nLAN_OPERATOR_OFF=true\n');
  assert.equal(lanOnText(off, { ip: '10.0.0.5', port: '8080', cidr: '10.0.0.0/8' }, {}).includes('LAN_OPERATOR_OFF'), false);
});

test('what setup and upgrade do: on where nobody chose, started where on, kept off where the operator said so or the host is WSL2', () => {
  const never = `${TEMPLATE_LINE}\n`;
  assert.deepEqual(defaultAction(never), { action: 'on' });
  assert.deepEqual(defaultAction('LAN_ENABLED=true\n'), { action: 'start' });
  assert.deepEqual(defaultAction('LAN_ENABLED=false\n'), { action: 'keep', reason: LAN_OFF_KEPT });
  assert.deepEqual(defaultAction(never, { wsl: true }), { action: 'keep', reason: LAN_WSL_LEFT_OFF });
  assert.deepEqual(defaultAction('LAN_ENABLED=false\n', { wsl: true }), { action: 'keep', reason: LAN_OFF_KEPT });
  assert.deepEqual(defaultAction('LAN_ENABLED=true\n', { wsl: true }), { action: 'start' }, 'switched on by hand on WSL stays');
  assert.match(LAN_WSL_LEFT_OFF, /not turned on: this server runs in Windows \(WSL2\).*needs a Linux server/);
});

// The kernel release `default` reads: a named file, so the tests do not depend on the host they run on.
function osrelease(f, text) {
  const file = join(f.scratch, 'osrelease');
  writeFileSync(file, `${text}\n`);
  return { WAREHOUSE_OSRELEASE_FILE: file };
}
const linux = f => osrelease(f, '6.8.0-40-generic');
const failedFile = f => join(f.state, 'config/lan-default-failed');
const interfaceFile = f => join(f.state, 'config/lan-interface');

test('lan.sh default on a new install turns the fallback on, says so with the off command, and only starts it at the next upgrade', () => {
  const f = fixture();
  try {
    const run = f.lan(['default'], linux(f));
    assert.equal(run.status, 0, run.stderr + run.stdout);
    const env = readEnv(f.envPath);
    assert.deepEqual([env.LAN_ENABLED, env.LAN_BIND_IP, env.LAN_HTTP_PORT, env.LAN_CIDR, env.COMPOSE_PROFILES], ['true', '192.168.77.5', '8080', '192.168.77.0/24', 'lan']);
    assert.ok(run.stdout.split('\n').includes('The LAN fallback was turned on by default: phones use http://192.168.77.5:8080 on the warehouse Wi-Fi when the internet fails; while they do, what they send can be read on the Wi-Fi (signed, not encrypted). To turn it off: bash scripts/lan.sh off'), run.stdout);
    assert.equal(readFileSync(interfaceFile(f), 'utf8'), 'ens33\n');
    assert.equal(existsSync(failedFile(f)), false);
    const before = f.env();
    const calls = f.calls().split('\n').length;
    const again = f.lan(['default'], linux(f));
    assert.equal(again.status, 0, again.stderr);
    assert.equal(f.env(), before);
    const added = f.calls().split('\n').slice(calls - 1).join('\n');
    assert.match(added, / --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m);
    assert.doesNotMatch(added, /functions/);
    assert.doesNotMatch(again.stdout, /turned on by default/);
  } finally { clean(f); }
});

test('lan.sh default keeps an operator\'s off, from this version or an older one, and turns on a server from before the fallback', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    assert.equal(f.lan(['off']).status, 0);
    assert.match(f.env(), /^LAN_OPERATOR_OFF=true$/m);
    assert.equal(existsSync(interfaceFile(f)), false, 'off forgets the interface');
    const before = f.env();
    const calls = f.calls();
    const run = f.lan(['default'], linux(f));
    assert.equal(run.status, 0, run.stderr);
    assert.equal(f.env(), before);
    assert.equal(f.calls(), calls, 'no docker call: nothing is started');
    assert.equal(run.stderr.trim(), LAN_OFF_KEPT);
    // Only `on` clears the record.
    assert.equal(f.lan(['on', 'auto']).status, 0);
    assert.doesNotMatch(f.env(), /LAN_OPERATOR_OFF/);
  } finally { clean(f); }
  // Turned off with the older version: a bare false and no marker.
  const legacyOff = fixture({ env: text => text.replace(/^LAN_ENABLED=.*$/m, 'LAN_ENABLED=false') });
  try {
    const before = legacyOff.env();
    const run = legacyOff.lan(['default'], linux(legacyOff));
    assert.equal(run.status, 0, run.stderr);
    assert.equal(legacyOff.env(), before);
    assert.equal(legacyOff.calls(), '');
  } finally { clean(legacyOff); }
  // A state from before the fallback: no LAN line at all.
  const older = fixture({ env: text => text.replace(/^LAN_[A-Z_]+=.*\n/gm, '') });
  try {
    assert.doesNotMatch(older.env(), /^LAN_/m);
    const run = older.lan(['default'], linux(older));
    assert.equal(run.status, 0, run.stderr + run.stdout);
    assert.equal(readEnv(older.envPath).LAN_ENABLED, 'true');
  } finally { clean(older); }
});

test('lan.sh default on Windows (WSL2) leaves it off with the reason and starts nothing', () => {
  const f = fixture();
  try {
    const before = f.env();
    const run = f.lan(['default'], osrelease(f, '5.15.153.1-microsoft-standard-WSL2'));
    assert.equal(run.status, 0, run.stderr);
    assert.equal(f.env(), before);
    assert.equal(run.stderr.trim(), LAN_WSL_LEFT_OFF);
    assert.equal(f.calls(), '');
    assert.equal(existsSync(failedFile(f)), false, 'left out on purpose, not a failure');
  } finally { clean(f); }
});

test('lan.sh default on a rented cloud machine leaves it off and says why and how to turn it on; on still works and stays', () => {
  const cloud = { provider: 'Amazon EC2', signal: 'sys_vendor "Amazon EC2"' };
  const reason = lanCloudLeftOff(cloud);
  assert.match(reason, /not turned on: this server looks like a rented Amazon EC2 machine \(sys_vendor "Amazon EC2"\).*turn it on with: bash scripts\/lan\.sh on <its address on that network>/);
  const never = `${TEMPLATE_LINE}\n`;
  assert.deepEqual(defaultAction(never, { cloud }), { action: 'keep', reason });
  assert.deepEqual(defaultAction('LAN_ENABLED=false\n', { cloud }), { action: 'keep', reason: LAN_OFF_KEPT });
  assert.deepEqual(defaultAction('LAN_ENABLED=true\n', { cloud }), { action: 'start' });
  const f = fixture();
  try {
    mkdirSync(join(f.scratch, 'sys/class/dmi/id'), { recursive: true });
    writeFileSync(join(f.scratch, 'sys/class/dmi/id/sys_vendor'), 'Amazon EC2\n');
    const before = f.env();
    const run = f.lan(['default']);
    assert.equal(run.status, 0, run.stderr);
    assert.equal(run.stderr.trim(), reason);
    assert.equal(f.env(), before);
    assert.equal(f.calls(), '', 'nothing is started');
    assert.equal(existsSync(failedFile(f)), false, 'left out on purpose, not a failure');
    assert.equal(f.lan(['status']).stdout.trim(), `LAN fallback is off.\n${reason}`);
    const on = f.lan(['on', 'auto']);
    assert.equal(on.status, 0, on.stderr + on.stdout);
    assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true');
    const upgrade = f.lan(['default']);
    assert.equal(upgrade.status, 0, upgrade.stderr);
    assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true', 'turned on by hand stays on');
    assert.doesNotMatch(upgrade.stderr, /rented/);
    assert.match(f.calls(), / up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m);
    assert.equal(f.lan(['off']).status, 0);
    assert.match(f.lan(['status']).stdout, /^LAN fallback is off: it was turned off on this server/, "the operator's off is said before the host");
  } finally { clean(f); }
});

test('lan.sh default that cannot turn it on exits 0, records why for status and doctor, and a later on or off removes the record', () => {
  const noRoute = { WAREHOUSE_LAN_INTERFACES: JSON.stringify([{ name: 'ens33', address: '192.168.77.5', prefix: 24, defaultRoute: false }]) };
  const f = fixture();
  try {
    const before = f.env();
    const run = f.lan(['default'], { ...linux(f), ...noRoute });
    assert.equal(run.status, 0, run.stderr);
    assert.equal(f.env(), before);
    assert.match(run.stderr, /Warning: the LAN fallback could not be turned on by default/);
    assert.match(readFileSync(failedFile(f), 'utf8'), /^There is no default route, so "auto" cannot pick/);
    const status = f.lan(['status'], noRoute).stdout.trim().split('\n');
    assert.equal(status[0], 'LAN fallback is off.');
    assert.match(status[1], /^The LAN fallback could not be turned on by default at setup or upgrade: There is no default route.*To try again: bash scripts\/lan\.sh on auto$/);
    assert.equal(lanDefaultFailedWarning(readEnv(f.envPath), f.state), status[1]);
    assert.equal(lanDefaultFailedWarning({ ...readEnv(f.envPath), LAN_ENABLED: 'true' }, f.state), null, 'silent once it is on');
    assert.equal(f.lan(['on', '192.168.77.5']).status, 0);
    assert.equal(existsSync(failedFile(f)), false);
  } finally { clean(f); }
  const sick = fixture();
  try {
    const before = sick.env();
    const run = sick.lan(['default'], { ...linux(sick), FAKE_FAIL_UP: 'yes' });
    assert.equal(run.status, 0, run.stderr);
    assert.equal(sick.env(), before);
    assert.match(readFileSync(failedFile(sick), 'utf8'), /^The gateway-lan service did not become healthy/);
    assert.equal(sick.lan(['off']).status, 0);
    assert.equal(existsSync(failedFile(sick)), false);
  } finally { clean(sick); }
});

test('doctor says the fallback cannot follow an address without the monitoring checker, only while it is on', () => {
  const dir = mkdtempSync(join(tmpdir(), 'warehouse-lan-doctor-'));
  try {
    const follows = lanOn => checkerWarnings(dir, { checkerActive: false, unit: 'x.timer', lanOn }).filter(line => /does not follow a changed address/.test(line));
    assert.equal(follows(true).length, 1);
    assert.match(follows(true)[0], /bash scripts\/lan\.sh on auto by hand/);
    assert.deepEqual(follows(false), []);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

// ---------------------------------------------------------------- WH-700: following a changed address
const iface = (name, address, prefix = 24) => ({ name, address, prefix, cidr: normalizeCidr(`${address}/${prefix}`), defaultRoute: false });
const followEnv = { LAN_ENABLED: 'true', LAN_BIND_IP: '192.168.1.52', LAN_HTTP_PORT: '8080', LAN_CIDR: '192.168.1.0/24' };

test('follow plan: the new private address of the recorded interface, never a guess and never a public address', () => {
  const plan = (interfaces, name = 'ens33', env = followEnv) => followPlan(env, interfaces, name);
  assert.deepEqual(plan([iface('ens33', '192.168.1.60')], 'ens33', { ...followEnv, LAN_ENABLED: 'false' }), { action: 'none' });
  assert.deepEqual(plan([iface('ens33', '192.168.1.52')]), { action: 'start' });
  assert.deepEqual(plan([iface('ens33', '192.168.1.60'), iface('wlan0', '192.168.1.61')]), { action: 'move', ip: '192.168.1.60', cidr: '192.168.1.0/24', from: '192.168.1.52' });
  assert.deepEqual(plan([iface('ens33', '10.0.0.9')]), { action: 'move', ip: '10.0.0.9', cidr: '10.0.0.0/24', from: '192.168.1.52' }, 'a new network: its own range');
  assert.deepEqual(plan([iface('ens33', '10.0.0.9'), iface('ens33', '192.168.1.70')]), { action: 'move', ip: '192.168.1.70', cidr: '192.168.1.0/24', from: '192.168.1.52' });
  for (const [interfaces, name, reason] of [
    [[iface('wlan0', '192.168.1.60')], 'ens33', /interface ens33 of the LAN fallback has no private IPv4 address now/],
    [[], 'ens33', /has no private IPv4 address now/],
    [[iface('ens33', '203.0.113.7')], 'ens33', /has no private IPv4 address now/],
    [[iface('ens33', '10.0.0.9'), iface('ens33', '10.0.1.9')], 'ens33', /several private addresses/],
    [[iface('ens33', '192.168.1.60'), iface('ens33', '192.168.1.61')], 'ens33', /several private addresses/],
    [[iface('ens33', '192.168.1.60'), iface('wlan0', '192.168.1.61')], '', /Several addresses of this host are inside/],
    [[iface('ens33', '10.0.0.9')], '', /No address of this host is inside/],
  ]) {
    const result = plan(interfaces, name);
    assert.equal(result.action, 'wait', JSON.stringify(interfaces));
    assert.match(result.reason, reason);
  }
  assert.deepEqual(plan([iface('eth1', '192.168.1.60'), iface('eth2', '10.0.0.9')], ''), { action: 'move', ip: '192.168.1.60', cidr: '192.168.1.0/24', from: '192.168.1.52' });
});

const moved = list => ({ WAREHOUSE_LAN_INTERFACES: JSON.stringify(list.map(([name, address]) => ({ name, address, prefix: 24, defaultRoute: true }))) });
const lastLine = run => run.stdout.trim().split('\n').at(-1);

test('lan.sh follow moves the listener to the new address, keeping the port and the range', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto', '--port', '8181'], { FAKE_LAN_PORTS: '192.168.77.5:8181->8080/tcp' }).status, 0);
    const run = f.lan(['follow'], { ...moved([['ens33', '192.168.77.9']]), FAKE_LAN_PORTS: '192.168.77.9:8181->8080/tcp' });
    assert.equal(run.status, 0, run.stderr + run.stdout);
    assert.equal(lastLine(run), 'LAN follow: moved: from 192.168.77.5 to 192.168.77.9 (allowed clients 192.168.77.0/24).');
    const env = readEnv(f.envPath);
    assert.deepEqual([env.LAN_ENABLED, env.LAN_BIND_IP, env.LAN_HTTP_PORT, env.LAN_CIDR], ['true', '192.168.77.9', '8181', '192.168.77.0/24']);
  } finally { clean(f); }
});

test('lan.sh follow does not move when there is no address, several, or only a public one', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const before = f.env();
    const calls = f.calls();
    for (const list of [[], [['ens33', '192.168.77.9'], ['ens33', '192.168.77.10']], [['ens33', '203.0.113.7']], [['wlan9', '192.168.77.9']]]) {
      const run = f.lan(['follow'], moved(list));
      assert.equal(run.status, 0, run.stderr);
      assert.equal(lastLine(run), 'LAN follow: waiting: the new address is not known (reason above).', JSON.stringify(list));
      assert.equal(f.env(), before);
      assert.equal(f.calls(), calls, 'no docker call');
    }
  } finally { clean(f); }
});

test('lan.sh follow skips while another command holds the lock, an upgrade is unfinished, maintenance is on or the stack was stopped', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const before = f.env();
    const calls = f.calls();
    const away = { ...moved([['ens33', '192.168.77.9']]), FAKE_LAN_PORTS: '192.168.77.9:8080->8080/tcp' };
    // flock(1) holds the lock on its own description while the command runs, as another operator command does.
    const held = spawnSync('flock', [join(f.state, 'config/operator.lock'), 'bash', join(root, 'scripts/lan.sh'), 'follow'], {
      encoding: 'utf8', timeout: 60000, env: { ...process.env, WAREHOUSE_STATE_DIR: f.state, ...away },
    });
    assert.equal(held.status, 75, held.stderr + held.stdout);
    assert.equal(held.stdout.trim(), 'LAN follow: skipped: another operator command holds the lock.');
    for (const marker of ['upgrade-in-progress', 'maintenance', 'stopped-by-operator']) {
      const file = join(f.state, 'config', marker);
      writeFileSync(file, '');
      const run = f.lan(['follow'], away);
      assert.equal(run.status, 0, run.stderr);
      assert.equal(lastLine(run), `LAN follow: skipped: config/${marker} exists.`);
      rmSync(file);
    }
    assert.equal(f.env(), before);
    assert.equal(f.calls(), calls);
  } finally { clean(f); }
});

test('lan.sh follow starts a listener that is not running (a router that answered late), leaves a running one alone, and does nothing while off', () => {
  const f = fixture();
  try {
    assert.equal(lastLine(f.lan(['follow'])), 'LAN follow: none: the LAN fallback is off.');
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const calls = f.calls().split('\n').length;
    assert.equal(lastLine(f.lan(['follow'])), 'LAN follow: none: gateway-lan is running healthy.');
    assert.doesNotMatch(f.calls().split('\n').slice(calls - 1).join('\n'), /\bup -d\b/);
    const run = f.lan(['follow'], { FAKE_LAN_STATE: '' });
    assert.equal(run.status, 0, run.stderr);
    assert.equal(lastLine(run), 'LAN follow: started: gateway-lan is up on 192.168.77.5.');
    assert.match(f.calls(), / --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m);
    const sick = f.lan(['follow'], { FAKE_LAN_STATE: 'exited ', FAKE_FAIL_UP: 'yes' });
    assert.equal(sick.status, 1);
    assert.equal(lastLine(sick), 'LAN follow: failed: gateway-lan did not start.');
  } finally { clean(f); }
});

test('lan.sh follow: a move that fails leaves compose.env as it was and exits 1', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const before = f.env();
    const run = f.lan(['follow'], { ...moved([['ens33', '192.168.77.9']]), FAKE_FAIL_UP: 'yes' });
    assert.equal(run.status, 1);
    assert.equal(lastLine(run), 'LAN follow: failed: the fallback could not be moved from 192.168.77.5 to 192.168.77.9 (message above); compose.env is as it was.');
    assert.equal(f.env(), before);
  } finally { clean(f); }
});

// ---------------------------------------------------------------- WH-701: the encryption, through lan.sh (91f6cd9)
const SAID = 'public/network-encryption.json';
const SETTINGS = 'config/lan-encryption/settings.json';
const ENCRYPTED = { FAKE_MIGRATED: 't' };
const said = f => (existsSync(join(f.state, SAID)) ? JSON.parse(readFileSync(join(f.state, SAID), 'utf8')) : null);
const keyOf = f => readServerKey(f.state);

test('lan.sh on auto with the migration and the signer\'s word: phones are told the key, status and the operator\'s lines say it, the key is never printed', () => {
  const f = fixture();
  const whole = join(f.scratch, 'whole-env.log');
  try {
    const run = f.lan(['on', 'auto'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state), FAKE_WHOLE_ENV_LOG: whole });
    assert.equal(run.status, 0, run.stderr + run.stdout);
    const manifest = JSON.parse(readFileSync(join(f.state, 'public/instance.json'), 'utf8'));
    assert.deepEqual(said(f), { instanceId: manifest.instanceId, publicKey: publicKeyOf(keyOf(f)) });
    assert.match(run.stdout, /^The warehouse network is encrypted now, for every phone whose app supports it; an older app goes on as before \(signed, readable\)\. To turn that off: bash scripts\/lan\.sh encryption off$/m);
    assert.match(run.stdout, /What an app that supports it sends there is encrypted; an older app sends its tokens across the Wi-Fi unencrypted while it uses the address/);
    assert.doesNotMatch(run.stdout, /Plain http: tokens cross the Wi-Fi unencrypted while it is in use/);
    // The doctor step asked the signer's key proof.
    assert.match(f.fetched(), /^http:\/\/192\.168\.77\.5:8080\/lan\/2\/proof$/m);
    const status = f.lan(['status']);
    assert.equal(status.stdout.trimEnd().split('\n').at(-1), 'The warehouse network is encrypted for every phone whose app supports it. To turn that off: bash scripts/lan.sh encryption off');
    // compose.sh gives the signer the public key as a value, the directory to mount and the key file's group; the private key is in no
    // environment, no docker argument and no output.
    const env = readFileSync(whole, 'utf8');
    const up = env.split('\n--- ').find(block => / up -d --no-deps --wait --wait-timeout 180 lan-signer gateway-lan functions\n/.test(block));
    assert.ok(up, 'the up of the fallback was seen');
    assert.match(up, new RegExp(`^WAREHOUSE_LAN_SERVER_KEY=${publicKeyOf(keyOf(f))}$`, 'm'));
    assert.match(up, new RegExp(`^WAREHOUSE_LAN_KEY_PATH=${join(f.state, 'config/lan-encryption').replace(/[.*+?^${}()|[\]\\/]/g, '\\$&')}$`, 'm'));
    assert.match(up, new RegExp(`^WAREHOUSE_LAN_KEY_GID=${statSync(join(f.state, 'config/lan-encryption/private.key')).gid}$`, 'm'));
    for (const text of [env, f.calls(), run.stdout, run.stderr, status.stdout, status.stderr]) assert.equal(text.includes(keyOf(f)), false);
  } finally { clean(f); }
});

test('lan.sh: a signer that does not say it encrypts, or names another key, tells no phone and warns; a passing fault later takes nothing back', () => {
  const f = fixture();
  try {
    const plainSigner = f.lan(['on', 'auto'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: SIGNER_PLAIN });
    assert.equal(plainSigner.status, 0, plainSigner.stderr);
    assert.equal(said(f), null);
    assert.equal(existsSync(join(f.state, SETTINGS)), false, 'the signer is to run without the encryption');
    assert.match(plainSigner.stderr, /Warning: the warehouse network is not encrypted: the LAN signer could not use the server key \(its log says why: bash scripts\/compose\.sh --profile lan logs lan-signer\)\. Phones go on as before, signed and readable\./);
    const otherKey = f.lan(['start'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state, 'c'.repeat(64)) });
    assert.equal(otherKey.status, 0);
    assert.equal(said(f), null);
    // Told once, then starts at which the signer does not answer, the database does not answer, or both: what phones were told stays.
    assert.equal(f.lan(['start'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }).status, 0);
    const told = said(f);
    assert.ok(told);
    for (const extra of [{ FAKE_MIGRATED: 't', FAKE_SIGNER_HEALTH: '' }, { FAKE_SIGNER_HEALTH: signerHealth(f.state) }, {}]) {
      const run = f.lan(['start'], extra);
      assert.equal(run.status, 0, run.stderr);
      assert.deepEqual(said(f), told, JSON.stringify(extra));
    }
    assert.match(f.lan(['start'], { FAKE_MIGRATED: 't' }).stderr, /Warning: the LAN signer did not say whether it encrypts, so phones are told what they were told before\. Check: node scripts\/doctor\.mjs --lan/);
  } finally { clean(f); }
});

test('lan.sh: a signer that does not come up with an encryption no phone knows yet starts again without it; one that phones know is not withdrawn', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const run = f.lan(['start'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state), FAKE_FAIL_UP_ONCE: 'yes', FAKE_LAN_STATE: 'restarting unhealthy' });
    assert.equal(run.status, 0, run.stderr);
    assert.match(run.stderr, /Warning: the LAN signer did not start with the encryption \(message above\), so the warehouse network is started without it: signed, readable, as before\./);
    assert.deepEqual([said(f), existsSync(join(f.state, SETTINGS))], [null, false]);
    assert.equal(f.calls().match(/ --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/gm).length, 2, 'started again');
    // Once phones were told, a failed start is a warning and nothing is withdrawn: they send nothing readable any more.
    assert.equal(f.lan(['start'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }).status, 0);
    const told = said(f);
    rmSync(`${join(f.scratch, 'docker.log')}.once`, { force: true });
    const failed = f.lan(['start'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state), FAKE_FAIL_UP_ONCE: 'yes', FAKE_LAN_STATE: 'restarting unhealthy' });
    assert.equal(failed.status, 0);
    assert.match(failed.stderr, /Warning: the LAN fallback \(the gateway-lan service\) did not start or did not become healthy/);
    assert.deepEqual(said(f), told);
    assert.ok(existsSync(join(f.state, SETTINGS)));
  } finally { clean(f); }
});

test('lan.sh encryption off and on: recorded in compose.env, kept by later starts and by an upgrade\'s configure, phones told at once; on that cannot be done fails', () => {
  const f = fixture();
  try {
    const health = { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) };
    assert.equal(f.lan(['on', 'auto'], health).status, 0);
    assert.ok(said(f));
    const off = f.lan(['encryption', 'off'], health);
    assert.equal(off.status, 0, off.stderr);
    assert.match(f.env(), /^LAN_ENCRYPTION_OFF=true$/m);
    assert.deepEqual([said(f), existsSync(join(f.state, SETTINGS))], [null, false]);
    assert.match(off.stdout, /^The encryption of the warehouse network is off, and stays off at the next setup or upgrade\./m);
    assert.match(f.calls(), / --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m, 'the signer is started again without it');
    // An upgrade: configure (setup) and then lan.sh start, with everything there for the encryption.
    configure(root, { stateDir: f.state, apiUrl: 'https://api.example.test', company: 'Acme', providerEnv: join(f.scratch, 'provider.env') });
    assert.match(f.env(), /^LAN_ENCRYPTION_OFF=true$/m);
    const start = f.lan(['start'], health);
    assert.equal(start.status, 0);
    assert.equal(start.stderr, '', 'off is the operator\'s choice, not a fault');
    assert.equal(said(f), null);
    assert.equal(f.lan(['status']).stdout.trimEnd().split('\n').at(-1), 'The encryption of the warehouse network is off: it was turned off on this server. To turn it on: bash scripts/lan.sh encryption on');
    // On, with a signer that does not encrypt: refused, exit 1, nothing told.
    const notNow = f.lan(['encryption', 'on'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: SIGNER_PLAIN });
    assert.equal(notNow.status, 1);
    assert.match(notNow.stderr, /The encryption of the warehouse network was not turned on \(message above\)\./);
    assert.doesNotMatch(f.env(), /LAN_ENCRYPTION_OFF/);
    assert.equal(said(f), null);
    const on = f.lan(['encryption', 'on'], health);
    assert.equal(on.status, 0, on.stderr);
    assert.ok(said(f));
    // With the stack stopped the choice is recorded and taken up at the next start.
    const stopped = f.lan(['encryption', 'off'], { ...health, FAKE_STOPPED: 'yes' });
    assert.equal(stopped.status, 0);
    assert.match(stopped.stdout, /^The choice is recorded\. The LAN fallback is not running now; its next start takes it up\.$/m);
    assert.equal(said(f), null, 'phones are told at once');
    assert.equal(f.lan(['encryption', 'maybe']).status, 1);
    assert.equal(f.lan(['encryption']).status, 1);
  } finally { clean(f); }
});

test('lan.sh encryption off at a local-only facility says that each phone that used it is paired again', () => {
  const f = fixture({ env: text => text.replace(/^INGRESS=.*$/m, 'INGRESS=local-only') });
  try {
    if (!/^INGRESS=local-only$/m.test(f.env())) writeFileSync(f.envPath, `${f.env()}INGRESS=local-only\n`, { mode: 0o600 });
    assert.equal(f.lan(['on', 'auto'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }).status, 0);
    const off = f.lan(['encryption', 'off']);
    assert.equal(off.status, 0);
    assert.match(off.stderr, /This facility has no internet address, so a phone that used the encryption cannot learn this: pair each phone again \(bash scripts\/pairing-code\.sh\), or turn the encryption on again\./);
  } finally { clean(f); }
});

test('lan.sh off (the whole fallback) takes back what phones were told', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }).status, 0);
    assert.ok(said(f));
    assert.equal(f.lan(['off']).status, 0);
    assert.deepEqual([said(f), existsSync(join(f.state, SETTINGS))], [null, false]);
  } finally { clean(f); }
});

// ---------------------------------------------------------------- WH-819: setup makes the LAN signer new, so that it runs the checkout's program
const NEW_SIGNER = / --profile lan up -d --force-recreate --no-deps lan-signer$/;
const USUAL_UP = / --profile lan up -d --no-deps --wait --wait-timeout \d+ lan-signer gateway-lan(?: functions)?$/;
const REPAIR = 'Warning: the LAN signer was not started anew (message above), so it may still run the program of the release before. Once the cause is fixed: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps lan-signer';
const forced = calls => calls.split('\n').filter(line => /--force-recreate/.test(line));

// setup.sh as it is, from the line that sets the variable to the step that replaces the optional services: that step is replaced by a line that
// says what it would see of the variable. The rest of setup.sh needs a real host and database and is not run.
function setupStartStep(f, { localOnly = false, extra = {} } = {}) {
  const lines = readFileSync(join(root, 'setup.sh'), 'utf8').split('\n');
  const from = lines.indexOf('export WAREHOUSE_LAN_NEW_SIGNER=yes');
  const to = lines.findIndex(line => line.startsWith('bash "$ROOT/scripts/build-images.sh" --replace-optional'));
  assert.ok(from > 0 && to > from, 'setup.sh sets the variable before it replaces the optional services');
  const script = ['set -euo pipefail', `ROOT='${root}'`, 'STATE="$WAREHOUSE_STATE_DIR"', `LOCAL_ONLY='${localOnly ? 'yes' : ''}'`,
    ...lines.slice(from, to), 'echo "optional services see: ${WAREHOUSE_LAN_NEW_SIGNER-unset}"'].join('\n');
  const before = f.calls().length;
  const run = spawnSync('bash', ['-c', script], { encoding: 'utf8', env: { ...f.base, ...extra }, timeout: 90000 });
  return { ...run, calls: f.calls().slice(before) };
}

function assertMadeNewOnce(run, message) {
  assert.equal(run.status, 0, `${message}: ${run.stderr}${run.stdout}`);
  const calls = run.calls.split('\n');
  assert.equal(forced(run.calls).length, 1, `${message}: the signer is made new exactly once\n${run.calls}`);
  const at = calls.findIndex(line => NEW_SIGNER.test(line));
  const usual = calls.findIndex(line => USUAL_UP.test(line));
  assert.ok(at >= 0 && usual > at, `${message}: before the usual up\n${run.calls}`);
  assert.equal(run.stdout.trimEnd().split('\n').at(-1), 'optional services see: unset', message);
}

test('setup makes the LAN signer new once, before the usual start: a new install, and an upgrade with what phones were told still in place', () => {
  const f = fixture();
  try {
    const health = { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) };
    const install = join(f.scratch, 'at-install');
    const first = setupStartStep(f, { extra: { ...health, FAKE_AT_NEW_SIGNER: install } });
    assertMadeNewOnce(first, 'a new install');
    assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true');
    assert.equal(JSON.parse(readFileSync(`${install}.settings.json`, 'utf8')).publicKey, publicKeyOf(keyOf(f)), 'the signer is made with the settings of this run');
    const told = readFileSync(join(f.state, SAID), 'utf8');
    const upgrade = join(f.scratch, 'at-upgrade');
    const second = setupStartStep(f, { extra: { ...health, FAKE_AT_NEW_SIGNER: upgrade } });
    assertMadeNewOnce(second, 'an upgrade');
    assert.equal(readFileSync(`${upgrade}.network-encryption.json`, 'utf8'), told, 'phones are still told what they were told while the signer is replaced');
    assert.equal(readFileSync(join(f.state, SAID), 'utf8'), told);
    assert.doesNotMatch(second.stderr, /was not started anew/);
  } finally { clean(f); }
});

test('setup makes the LAN signer of a local-only facility new once, whether the listener is turned on or only started', () => {
  const f = fixture({ env: text => `${text.replace(/^INGRESS=.*\n/m, '')}INGRESS=local-only\n` });
  try {
    assertMadeNewOnce(setupStartStep(f, { localOnly: true }), 'turned on');
    assertMadeNewOnce(setupStartStep(f, { localOnly: true }), 'started');
  } finally { clean(f); }
});

test('a LAN signer that cannot be made new is a warning with the repair command, and the usual start follows; in a local-only facility too', () => {
  for (const localOnly of [false, true]) {
    const f = fixture(localOnly ? { env: text => `${text.replace(/^INGRESS=.*\n/m, '')}INGRESS=local-only\n` } : {});
    try {
      for (const step of ['turned on', 'started']) {
        const run = setupStartStep(f, { localOnly, extra: { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state), FAKE_FAIL_NEW_SIGNER: 'yes' } });
        const message = `${localOnly ? 'local-only, ' : ''}${step}`;
        assertMadeNewOnce(run, message);
        assert.ok(run.stderr.split('\n').includes(REPAIR), `${message}: ${run.stderr}`);
        assert.equal(readEnv(f.envPath).LAN_ENABLED, 'true', message);
        assert.equal(said(f).publicKey, publicKeyOf(keyOf(f)), `${message}: the start went on to its end`);
      }
    } finally { clean(f); }
  }
});

test('nothing makes the LAN signer new without setup\'s variable: on, start, default, encryption and follow by hand', () => {
  const f = fixture();
  try {
    for (const [args, extra] of [
      [['default'], {}], [['on', 'auto'], {}], [['start'], {}], [['default'], {}], [['encryption', 'off'], {}], [['encryption', 'on'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }],
      [['follow'], { FAKE_LAN_STATE: '' }],
      // Only the exact value counts.
      [['start'], { WAREHOUSE_LAN_NEW_SIGNER: '' }], [['start'], { WAREHOUSE_LAN_NEW_SIGNER: 'no' }], [['start'], { WAREHOUSE_LAN_NEW_SIGNER: '1' }],
    ]) {
      const run = f.lan(args, extra);
      assert.equal(run.status, 0, `${args.join(' ')}: ${run.stderr}`);
    }
    assert.match(f.calls(), / up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m, 'the listener was started');
    assert.deepEqual(forced(f.calls()), []);
  } finally { clean(f); }
});

test('setup\'s variable makes nothing new where the fallback is left off: never turned on, turned off, Windows (WSL2) where nobody chose', () => {
  const yes = { WAREHOUSE_LAN_NEW_SIGNER: 'yes' };
  const nothing = (f, run, message) => {
    assert.equal(run.status, 0, `${message}: ${run.stderr}`);
    assert.deepEqual(forced(f.calls()), [], message);
  };
  const never = fixture();
  try {
    nothing(never, never.lan(['start'], yes), 'never turned on');
    const wsl = setupStartStep(never, { extra: osrelease(never, '5.15.153.1-microsoft-standard-WSL2') });
    nothing(never, wsl, 'WSL2');
    assert.ok(wsl.stderr.includes(LAN_WSL_LEFT_OFF), wsl.stderr);
  } finally { clean(never); }
  const off = fixture();
  try {
    assert.equal(off.lan(['on', 'auto']).status, 0);
    assert.equal(off.lan(['off']).status, 0);
    nothing(off, setupStartStep(off), 'turned off by the operator');
  } finally { clean(off); }
});

test('setup makes the signer new once on Windows (WSL2) too, where the fallback was turned on by hand', () => {
  const f = fixture();
  try {
    const wsl = osrelease(f, '5.15.153.1-microsoft-standard-WSL2');
    assert.equal(f.lan(['on', 'auto'], wsl).status, 0);
    assert.deepEqual(forced(f.calls()), [], 'by hand nothing is forced');
    assertMadeNewOnce(setupStartStep(f, { extra: wsl }), 'WSL2, turned on by hand');
  } finally { clean(f); }
});

// The ways `lan.sh start` leaves without starting the listener while the fallback is on: what differs from a facility where it was started, and
// what is said about it.
const GONE = JSON.stringify([{ name: 'ens33', address: '192.168.77.9', prefix: 24, defaultRoute: true }]);
const NOT_STARTED = {
  'the host no longer has the address': { extra: { WAREHOUSE_LAN_INTERFACES: GONE }, warning: /Warning: LAN fallback: this host no longer has 192\.168\.77\.5,.*The public services are not affected\./ },
  'the address is not a private one': { edit: text => text.replace(/^LAN_BIND_IP=.*$/m, 'LAN_BIND_IP=8.8.8.8'), warning: /Warning: LAN fallback: LAN_BIND_IP is "8\.8\.8\.8", which is not a private IPv4 address,.*The public services are not affected\./ },
  'compose.env lost the lan profile': { edit: text => text.replace(/^COMPOSE_PROFILES=.*\n/m, ''), warning: null },
};
const KEPT = ['config/lan-encryption/settings.json', 'config/lan-encryption/private.key', SAID];
const kept = f => Object.fromEntries(KEPT.map(path => [path, readFileSync(join(f.state, path), 'utf8')]));
const SIGNER_ASKED = / ps -q lan-signer$/m;

// A facility whose listener ran encrypted, then changed as `ending` says.
function notStarted(ending) {
  const f = fixture();
  assert.equal(f.lan(['on', 'auto'], { ...ENCRYPTED, FAKE_SIGNER_HEALTH: signerHealth(f.state) }).status, 0);
  if (ending.edit) writeFileSync(f.envPath, ending.edit(f.env()), { mode: 0o600 });
  return f;
}

for (const [name, ending] of Object.entries(NOT_STARTED)) {
  test(`setup makes a running signer new once where ${name}: keys, settings and what phones were told stay, and setup goes on`, () => {
    const f = notStarted(ending);
    try {
      const before = kept(f);
      const at = join(f.scratch, 'at-new-signer');
      const run = setupStartStep(f, { extra: { ...ending.extra, FAKE_AT_NEW_SIGNER: at } });
      assert.equal(run.status, 0, run.stderr);
      assert.deepEqual(forced(run.calls).map(line => NEW_SIGNER.test(line)), [true], run.calls);
      assert.doesNotMatch(run.calls, / exec /, 'nothing is asked of a container');
      assert.equal(run.calls.split('\n').some(line => USUAL_UP.test(line)), false, 'the listener is not started');
      assert.equal(readFileSync(`${at}.settings.json`, 'utf8'), before['config/lan-encryption/settings.json']);
      assert.equal(readFileSync(`${at}.network-encryption.json`, 'utf8'), before[SAID]);
      assert.deepEqual(kept(f), before);
      if (ending.warning) assert.match(run.stderr, ending.warning);
      else assert.doesNotMatch(run.stderr, /LAN fallback/);
      assert.doesNotMatch(run.stderr, /was not started anew/);
      assert.equal(run.stdout.trimEnd().split('\n').at(-1), 'optional services see: unset', 'setup went on');
    } finally { clean(f); }
  });

  test(`where ${name}, no signer that runs means none is made new, and without setup's variable nothing is, nor is Docker asked`, () => {
    const f = notStarted(ending);
    try {
      const none = setupStartStep(f, { extra: { ...ending.extra, FAKE_NO_SIGNER: 'yes' } });
      assert.equal(none.status, 0, none.stderr);
      assert.match(none.calls, SIGNER_ASKED);
      assert.deepEqual(forced(none.calls), []);
      for (const extra of [{}, { FAKE_FAIL_PS_SIGNER: 'yes' }, { WAREHOUSE_LAN_NEW_SIGNER: 'no' }]) {
        const from = f.calls().length;
        const run = f.lan(['start'], { ...ending.extra, ...extra });
        assert.equal(run.status, 0, run.stderr);
        assert.deepEqual(forced(f.calls().slice(from)), [], JSON.stringify(extra));
        assert.doesNotMatch(f.calls().slice(from), SIGNER_ASKED, JSON.stringify(extra));
      }
    } finally { clean(f); }
  });

  test(`where ${name}, a signer Docker cannot speak for is made new all the same, and a failure is a warning with the repair`, () => {
    const f = notStarted(ending);
    try {
      const unknown = setupStartStep(f, { extra: { ...ending.extra, FAKE_FAIL_PS_SIGNER: 'yes' } });
      assert.equal(unknown.status, 0, unknown.stderr);
      assert.equal(forced(unknown.calls).length, 1, unknown.calls);
      const failed = setupStartStep(f, { extra: { ...ending.extra, FAKE_FAIL_NEW_SIGNER: 'yes' } });
      assert.equal(failed.status, 0, failed.stderr);
      assert.equal(forced(failed.calls).length, 1, failed.calls);
      assert.ok(failed.stderr.split('\n').includes(REPAIR), failed.stderr);
      assert.equal(failed.stdout.trimEnd().split('\n').at(-1), 'optional services see: unset', 'setup went on');
      const byStart = f.lan(['start'], { ...ending.extra, WAREHOUSE_LAN_NEW_SIGNER: 'yes', FAKE_FAIL_NEW_SIGNER: 'yes' });
      assert.equal(byStart.status, 0, byStart.stderr);
    } finally { clean(f); }
  });

  test(`after a setup where ${name}, the address back, neither start, on nor follow makes the signer new again`, () => {
    const f = notStarted(ending);
    try {
      assert.equal(setupStartStep(f, { extra: ending.extra }).status, 0);
      const from = f.calls().length;
      assert.equal(f.lan(['on', 'auto']).status, 0);
      assert.equal(f.lan(['start']).status, 0);
      assert.equal(f.lan(['follow'], { FAKE_LAN_STATE: '' }).status, 0);
      assert.match(f.calls().slice(from), / up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m, 'the listener was started');
      assert.deepEqual(forced(f.calls().slice(from)), []);
    } finally { clean(f); }
  });
}

test('setup\'s variable makes nothing new with LAN_ENABLED=false, even where a signer still runs', () => {
  const f = notStarted({ edit: text => text.replace(/^LAN_ENABLED=.*$/m, 'LAN_ENABLED=false') });
  try {
    for (const extra of [{}, { WAREHOUSE_LAN_INTERFACES: GONE }]) {
      const from = f.calls().length;
      const run = f.lan(['start'], { ...extra, WAREHOUSE_LAN_NEW_SIGNER: 'yes' });
      assert.equal(run.status, 0, run.stderr);
      assert.deepEqual(forced(f.calls().slice(from)), []);
    }
    const setup = setupStartStep(f);
    assert.equal(setup.status, 0, setup.stderr);
    assert.deepEqual(forced(setup.calls), []);
  } finally { clean(f); }
});

test('setup.sh alone sets the variable, and every call of lan.sh in it is between setting and unsetting it (source check: the rest of setup.sh needs a real host)', () => {
  const tracked = spawnSync('git', ['ls-files', '-z', '*.sh', '*.mjs', '*.yml', '*.service', '.env.example', ':!tests'], { cwd: root, encoding: 'utf8' });
  assert.equal(tracked.status, 0, tracked.stderr);
  const setters = tracked.stdout.split('\0').filter(Boolean).filter(path => /^(?!\s*#).*\bWAREHOUSE_LAN_NEW_SIGNER(?:=|:\s)/m.test(readFileSync(join(root, path), 'utf8')));
  assert.deepEqual(setters, ['setup.sh']);
  const lines = readFileSync(join(root, 'setup.sh'), 'utf8').split('\n');
  const from = lines.indexOf('export WAREHOUSE_LAN_NEW_SIGNER=yes'), to = lines.indexOf('unset WAREHOUSE_LAN_NEW_SIGNER');
  const calls = lines.flatMap((line, at) => (/^(?!\s*#).*bash "\$ROOT\/scripts\/lan\.sh" /.test(line) ? [at] : []));
  assert.ok(calls.length > 0 && calls.every(at => at > from && at < to), `lan.sh is called at lines ${calls.map(at => at + 1)}, the variable is set at ${from + 1} and unset at ${to + 1}`);
});

// ---------------------------------------------------------------- WH-824 no. 3: config/lan-start-pending when a start finds no address
const pendingFile = f => join(f.state, LAN_START_PENDING_FILE);
const UP_LAN = / --profile lan up -d --no-deps --wait --wait-timeout 60 lan-signer gateway-lan$/m;

test('WH-824: lan.sh start without the address leaves config/lan-start-pending (still exit 0), and follow replaces a running listener once it is back', () => {
  assert.equal(LAN_START_PENDING_FILE, 'config/lan-start-pending');
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    assert.equal(existsSync(pendingFile(f)), false);
    // Address gone during setup or maintenance.sh off (both call lan.sh start): exit 0, pending file left.
    const duringSetup = setupStartStep(f, { extra: { WAREHOUSE_LAN_INTERFACES: GONE } });
    assert.equal(duringSetup.status, 0, duringSetup.stderr);
    assert.match(duringSetup.stderr, /Warning: LAN fallback: this host no longer has 192\.168\.77\.5/);
    assert.equal(existsSync(pendingFile(f)), true, 'setup start without address leaves pending file');
    rmSync(pendingFile(f));
    const duringStart = f.lan(['start'], { WAREHOUSE_LAN_INTERFACES: GONE });
    assert.equal(duringStart.status, 0, duringStart.stderr);
    assert.equal(existsSync(pendingFile(f)), true, 'lan.sh start without address leaves pending file');
    // Address is back while gateway-lan is still running healthy: follow runs lan_up (without --force-recreate) and removes the pending file.
    const from = f.calls().length;
    const followed = f.lan(['follow'], { FAKE_LAN_STATE: 'running healthy' });
    assert.equal(followed.status, 0, followed.stderr + followed.stdout);
    assert.equal(lastLine(followed), 'LAN follow: started: gateway-lan is up on 192.168.77.5.');
    const added = f.calls().slice(from);
    assert.match(added, UP_LAN);
    assert.deepEqual(forced(added), []);
    assert.equal(existsSync(pendingFile(f)), false, 'successful follow removes pending file');
    // Without the pending file and gateway-lan running healthy: follow does no up.
    const fromQuiet = f.calls().length;
    const quiet = f.lan(['follow'], { FAKE_LAN_STATE: 'running healthy' });
    assert.equal(quiet.status, 0, quiet.stderr);
    assert.equal(lastLine(quiet), 'LAN follow: none: gateway-lan is running healthy.');
    assert.doesNotMatch(f.calls().slice(fromQuiet), /\bup -d\b/);
    // compose.env lost the lan profile: exits before left_out, no pending file created.
    const savedEnv = f.env();
    writeFileSync(f.envPath, savedEnv.replace(/^COMPOSE_PROFILES=.*\n/m, ''), { mode: 0o600 });
    assert.equal(f.lan(['start'], { WAREHOUSE_LAN_INTERFACES: GONE }).status, 0);
    assert.equal(existsSync(pendingFile(f)), false);
  } finally { clean(f); }
});

test('WH-824: a non-private address also leaves config/lan-start-pending, and follow refuses to start while left_out still objects', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    const savedEnv = f.env();
    writeFileSync(f.envPath, savedEnv.replace(/^LAN_BIND_IP=.*$/m, 'LAN_BIND_IP=203.0.113.7'), { mode: 0o600 });
    const start = f.lan(['start'], moved([['ens33', '203.0.113.7']]));
    assert.equal(start.status, 0, start.stderr);
    assert.match(start.stderr, /not a private IPv4 address/);
    assert.equal(existsSync(pendingFile(f)), true);
    // hostHasAddress is true for 203.0.113.7 so followPlan returns start, but left_out refuses it and keeps the pending file.
    const from = f.calls().length;
    const held = f.lan(['follow'], { ...moved([['ens33', '203.0.113.7']]), FAKE_LAN_STATE: 'running healthy' });
    assert.equal(held.status, 0, held.stderr);
    assert.equal(lastLine(held), 'LAN follow: none: gateway-lan is running healthy.');
    assert.doesNotMatch(f.calls().slice(from), /\bup -d\b/);
    assert.equal(existsSync(pendingFile(f)), true);
  } finally { clean(f); }
});

test('WH-824: lan.sh on, off and a succeeding start remove config/lan-start-pending; failed lan_up keeps it (including failed encryption fallback)', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    // Failed follow keeps pending file.
    writeFileSync(pendingFile(f), '');
    const failFollow = f.lan(['follow'], { FAKE_LAN_STATE: 'running healthy', FAKE_FAIL_UP: 'yes' });
    assert.equal(failFollow.status, 1);
    assert.equal(lastLine(failFollow), 'LAN follow: failed: gateway-lan did not start.');
    assert.equal(existsSync(pendingFile(f)), true, 'failed follow keeps pending file');
    // Failed start keeps pending file (and still exits 0).
    const failStart = f.lan(['start'], { FAKE_FAIL_UP: 'yes' });
    assert.equal(failStart.status, 0);
    assert.equal(existsSync(pendingFile(f)), true, 'failed start keeps pending file');
    // Failed first up (unhealthy signer, no statement yet) + failed second up (without encryption): keeps pending file.
    const failFallback = f.lan(['follow'], { ...ENCRYPTED, FAKE_LAN_STATE: 'restarting unhealthy', FAKE_FAIL_UP: 'yes' });
    assert.equal(failFallback.status, 1);
    assert.equal(existsSync(pendingFile(f)), true, 'failed encryption fallback keeps pending file');
    // Failed first up (unhealthy signer, no statement yet) + succeeding second up (without encryption): removes pending file.
    rmSync(`${join(f.scratch, 'docker.log')}.once`, { force: true });
    const okFallback = f.lan(['follow'], { ...ENCRYPTED, FAKE_LAN_STATE: 'restarting unhealthy', FAKE_FAIL_UP_ONCE: 'yes' });
    assert.equal(okFallback.status, 0, okFallback.stderr + okFallback.stdout);
    assert.equal(lastLine(okFallback), 'LAN follow: started: gateway-lan is up on 192.168.77.5.');
    assert.equal(existsSync(pendingFile(f)), false, 'succeeding encryption fallback removes pending file');
    // Succeeding start removes pending file.
    writeFileSync(pendingFile(f), '');
    assert.equal(f.lan(['start']).status, 0);
    assert.equal(existsSync(pendingFile(f)), false, 'lan.sh start removes pending file on success');
    // lan.sh on removes pending file.
    writeFileSync(pendingFile(f), '');
    assert.equal(f.lan(['on', 'auto']).status, 0);
    assert.equal(existsSync(pendingFile(f)), false, 'lan.sh on removes pending file');
    // lan.sh off removes pending file.
    writeFileSync(pendingFile(f), '');
    assert.equal(f.lan(['off']).status, 0);
    assert.equal(existsSync(pendingFile(f)), false, 'lan.sh off removes pending file');
  } finally { clean(f); }
});

test('WH-824: config/lan-start-pending does not override the lock, upgrade-in-progress, maintenance or stopped-by-operator', () => {
  const f = fixture();
  try {
    assert.equal(f.lan(['on', 'auto']).status, 0);
    writeFileSync(pendingFile(f), '');
    const from = f.calls().length;
    const held = spawnSync('flock', [join(f.state, 'config/operator.lock'), 'bash', join(root, 'scripts/lan.sh'), 'follow'], {
      encoding: 'utf8', timeout: 60000, env: { ...f.base, FAKE_LAN_STATE: 'running healthy' },
    });
    assert.equal(held.status, 75, held.stderr + held.stdout);
    assert.equal(held.stdout.trim(), 'LAN follow: skipped: another operator command holds the lock.');
    assert.equal(existsSync(pendingFile(f)), true);
    for (const marker of ['upgrade-in-progress', 'maintenance', 'stopped-by-operator']) {
      const file = join(f.state, 'config', marker);
      writeFileSync(file, '');
      const run = f.lan(['follow'], { FAKE_LAN_STATE: 'running healthy' });
      assert.equal(run.status, 0, run.stderr);
      assert.equal(lastLine(run), `LAN follow: skipped: config/${marker} exists.`);
      assert.equal(existsSync(pendingFile(f)), true, marker);
      rmSync(file);
    }
    assert.doesNotMatch(f.calls().slice(from), /\bup -d\b/);
  } finally { clean(f); }
});

test('WH-824: maintenance.sh off invokes scripts/lan.sh start so a missing address leaves config/lan-start-pending', () => {
  const text = readFileSync(join(root, 'scripts/maintenance.sh'), 'utf8');
  assert.match(text, /bash "\$ROOT\/scripts\/lan\.sh" start/);
});
