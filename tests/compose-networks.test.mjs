import test from 'node:test';
import assert from 'node:assert/strict';
import { appendFileSync, cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { configure } from '../scripts/configure.mjs';
import { composeAvailable, renderCompose, renderedCompose, renderedComposeEnv } from './compose-render.mjs';

const read = path => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
// CI always has Docker Compose; a contributor machine without it skips, visibly.
const skip = !composeAvailable() && !process.env.CI ? 'docker compose is not installed' : false;

function topology() {
  const { services, networks } = renderedCompose();
  const members = {};      // network -> services
  const names = {};        // DNS name -> { service, network }[]
  for (const [service, definition] of Object.entries(services)) {
    for (const [network, options] of Object.entries(definition.networks ?? {})) {
      (members[network] ??= []).push(service);
      for (const name of [service, ...(options?.aliases ?? [])]) (names[name] ??= []).push({ service, network });
    }
  }
  const reaches = (from, name) => (names[name] ?? []).some(target => members[target.network].includes(from));
  const peers = service => [...new Set(Object.keys(services[service].networks).flatMap(network => members[network]))].filter(other => other !== service).sort();
  return { services, networks, members, names, reaches, peers };
}

// Host names a service is configured to connect to: URLs and DSNs in its
// environment, and variables whose whole value is a service name.
function configuredHosts(definition, names) {
  const hosts = new Set();
  for (const value of Object.values(definition.environment ?? {})) {
    const text = String(value ?? '');
    if (names[text]) hosts.add(text);
    for (const match of text.matchAll(/(?:\/\/|@)([a-z][a-z0-9-]*):\d+/g)) if (names[match[1]]) hosts.add(match[1]);
  }
  return hosts;
}

test('the database is reachable only from the services that use it', { skip }, () => {
  const { networks, members, peers } = topology();
  assert.deepEqual(Object.keys(networks).sort(), ['database', 'default', 'lan-hop', 'renderer']);
  // The renderer network has no route out: only the function runtime and the renderer are on it.
  assert.equal(networks.renderer.internal, true);
  assert.deepEqual(members.renderer.slice().sort(), ['functions', 'pdf-renderer']);
  // The lan-hop network (WH-133) has no route out either: only the LAN gateway and its signer are on it.
  assert.equal(networks['lan-hop'].internal, true);
  assert.deepEqual(members['lan-hop'].slice().sort(), ['gateway-lan', 'lan-signer']);
  assert.deepEqual(peers('pdf-renderer'), ['functions']);
  assert.deepEqual(peers('db'), ['rest', 'storage', 'supavisor']);
  // The gateway, the function runtime and the helpers that parse outside input
  // share no network with the database.
  for (const service of ['gateway', 'functions', 'pdf-renderer', 'cups', 'sensor-bridge']) {
    const reachable = peers(service);
    for (const guarded of ['db']) assert.ok(!reachable.includes(guarded), `${service} can reach ${guarded}`);
  }
});

test('every service still shares a network with each host it is configured to call', { skip }, () => {
  const { services, names, reaches } = topology();
  const wanted = Object.fromEntries(Object.entries(services).map(([service, definition]) => [service, configuredHosts(definition, names)]));
  // Hosts that are named in mounted configuration or in code rather than in the environment.
  for (const match of read('docker/nginx/api-http.conf').matchAll(/^\s+server ([a-z0-9-]+):\d+ resolve;$/gm)) wanted.gateway.add(match[1]);
  assert.match(read('docker/volumes/pooler/pooler.exs'), /"db_host" => "db"/);
  wanted.supavisor.add('db');
  wanted.functions.add('cups'); // the CUPS queue address (functions/_shared/print-config.ts CUPS_SERVER_URL)

  assert.deepEqual([...wanted.gateway].sort(), ['functions', 'rest', 'storage']);
  // Storage does not use PostgREST (no depends_on rest); the function runtime calls PostgREST and Storage
  // directly (SUPABASE_REST_URL, SUPABASE_STORAGE_URL, functions/_shared/supabase-rest.ts) and keeps SUPABASE_URL for the gateway.
  assert.deepEqual([...wanted.storage].sort(), ['db']);
  assert.deepEqual(Object.keys(services.storage.depends_on ?? {}), ['db']);
  assert.deepEqual([...wanted.functions].sort(), ['cups', 'gateway', 'pdf-renderer', 'rest', 'storage']);
  assert.equal(services.functions.environment.SUPABASE_REST_URL, 'http://rest:3000');
  assert.equal(services.functions.environment.SUPABASE_STORAGE_URL, 'http://storage:5000');
  // The sensor bridge posts to the ingest function through the gateway and calls nothing else here.
  assert.deepEqual([...wanted['sensor-bridge']].sort(), ['gateway']);
  for (const service of ['rest', 'supavisor']) assert.ok(wanted[service].has('db'), `${service} names the database`);
  for (const [service, hosts] of Object.entries(wanted)) {
    for (const host of hosts) assert.ok(reaches(service, host), `${service} cannot resolve ${host}`);
  }
  // depends_on only orders start-up, but a healthcheck that calls the service's
  // own name must find it on every network the service is attached to.
  for (const [service, definition] of Object.entries(services)) {
    const probe = JSON.stringify(definition.healthcheck?.test ?? '');
    for (const match of probe.matchAll(/http:\/\/([a-z][a-z0-9-]*):\d+/g)) {
      if (!['localhost'].includes(match[1])) assert.equal(match[1], service, `${service} healthcheck calls ${match[1]}`);
    }
  }
  // Studio and postgres-meta were removed (they ran SQL without a login), and with them the `admin` network.
  assert.equal('studio' in services, false);
  assert.equal('meta' in services, false);
  assert.equal('admin' in renderedCompose().networks, false);
  // The network table in docs/ARCHITECTURE.md names exactly the rendered networks and their members.
  const rows = [...read('docs/ARCHITECTURE.md').matchAll(/^\| `([a-z-]+)` \| ([^|]+)\|/gm)];
  assert.deepEqual(rows.map(match => match[1]).sort(), Object.keys(renderedCompose().networks).sort());
  for (const [, network, list] of rows) {
    const documentedMembers = list.split(',').map(name => name.replace(/\s*\([^)]*\)/g, '').trim()).filter(Boolean).sort();
    assert.deepEqual(documentedMembers, topology().members[network].slice().sort(), `ARCHITECTURE.md members of ${network}`);
  }
  // The renderer answers inside its own healthcheck, on localhost, and has no other network.
  assert.match(JSON.stringify(services['pdf-renderer'].healthcheck.test), /http:\/\/localhost:3000\/health/);
  assert.deepEqual(Object.keys(services['pdf-renderer'].networks), ['renderer']);
  // The gateway DNS regression moves the functions container on `default`; `renderer` is the internal PDF network.
  assert.deepEqual(Object.keys(services.functions.networks).sort(), ['default', 'renderer']);
  // The function runtime never waits for the renderer: a renderer restart must not block or restart it.
  assert.deepEqual(Object.keys(services.functions.depends_on), ['db']);
  assert.equal(services.functions.environment.PDF_RENDERER_URL, 'http://pdf-renderer:3000');
  assert.deepEqual(Object.keys(services['sensor-bridge'].networks), ['default']);
});

test('the LAN gateway is in profile lan, on the default and lan-hop networks only, and reaches what the gateway reaches and nothing else', { skip }, () => {
  const { services, reaches, peers, members } = topology();
  assert.deepEqual(services['gateway-lan'].profiles, ['lan']);
  assert.deepEqual(Object.keys(services['gateway-lan'].networks).sort(), ['default', 'lan-hop']); // lan-hop: the inner server is reachable by the signer only (WH-133)
  assert.ok(members.default.includes('gateway-lan'));
  // The upstream names its routes file uses (api-http.conf) resolve from it; the database does not.
  for (const match of read('docker/nginx/api-http.conf').matchAll(/^\s+server ([a-z0-9-]+):\d+ resolve;$/gm)) assert.ok(reaches('gateway-lan', match[1]), `gateway-lan cannot resolve ${match[1]}`);
  assert.ok(!peers('gateway-lan').includes('db'), 'gateway-lan cannot reach the database');
  assert.equal(services['gateway-lan'].networks.renderer, undefined);
  // Only the gateway's own profile-less services start without it: the LAN service is not part of a default `up`.
  assert.equal(services.gateway.profiles, undefined);
});

test('operator probes run in a container that shares a network with their target', { skip }, () => {
  const { reaches } = topology();
  for (const path of ['tests/gateway-dns-check.sh', 'tests/pooler-check.sh']) {
    const source = read(path);
    // Split the script at each probe container; every host named up to the next one belongs to it.
    const parts = source.split(/(?:probe_from |exec -T )([a-z][a-z-]*)\b/);
    let checked = 0;
    for (let index = 1; index < parts.length; index += 2) {
      const from = parts[index];
      const body = path === 'tests/gateway-dns-check.sh' ? source : parts[index + 1];
      for (const match of body.matchAll(/http:\/\/([a-z][a-z0-9-]*):\d+|-h ([a-z][a-z0-9-]*) /g)) {
        const host = match[1] ?? match[2];
        assert.ok(reaches(from, host) || host === from, `${path}: ${from} cannot reach ${host}`);
        checked += 1;
      }
    }
    assert.ok(checked > 0, `${path}: no probe was read`);
  }
  // The renderer is probed from the function runtime (the path PDFs take), which must be on its network.
  assert.ok(reaches('functions', 'pdf-renderer'), 'functions cannot resolve pdf-renderer');
  assert.match(read('scripts/watch.mjs'), /const PDF_PROBE = '[^']*\/dev\/tcp\/pdf-renderer\/3000/);
  assert.match(read('scripts/watch.mjs'), /ctx\.compose\(\['exec', '-T', 'functions', 'bash', '-c', PDF_PROBE\]\)/);
  // The health check (scripts/watch.mjs, run by health-check.sh) probes the gateway from the storage container, which shares the
  // default network with the gateway, and reads the public key under the name that container has for it.
  assert.ok(reaches('storage', 'gateway'), 'storage cannot resolve gateway');
  assert.match(read('scripts/watch.mjs'), /ctx\.compose\(\['exec', '-T', 'storage', 'node', '--input-type=module'\]/);
  assert.match(read('scripts/watch.mjs'), /'http:\/\/gateway:8000\/rest\/v1\/rpc\/get_public_config'/);
  assert.doesNotMatch(read('scripts/watch.mjs'), /SUPABASE_ANON_KEY/);
  assert.equal(renderedCompose().services.storage.environment.ANON_KEY.length > 20, true);
});

test('storage names its database superuser and does not install roles (its migrator reads both)', { skip }, () => {
  const { environment } = renderedCompose().services.storage;
  assert.equal(environment.DB_SUPER_USER, 'supabase_storage_admin');
  assert.equal(environment.DB_INSTALL_ROLES, 'false');
  assert.equal(environment.REQUEST_ID_HEADER, 'x-request-id', 'storage logs the id the gateway sends');
});

test('every service has bounded logs', { skip }, () => {
  const { services } = renderedCompose();
  for (const [service, definition] of Object.entries(services)) {
    // The gateways write a line per request, so they keep ten files of the same size instead of three.
    const files = service === 'gateway' || service === 'gateway-lan' ? '10' : '3';
    assert.deepEqual(definition.logging, { driver: 'json-file', options: { 'max-file': files, 'max-size': '10m' } }, `${service} logs are unbounded`);
  }
});

test('the sensor bridge needs no variable to render, so installations that never set one keep working', () => {
  // `${X:?}` here would make every `compose --profile '*'` command (build-images,
  // stop.sh, rotate-keys) fail on an installation without the SENSOR lines.
  const compose = read('docker/docker-compose.yml');
  const rest = compose.slice(compose.indexOf('\n  sensor-bridge:\n') + 1);
  const block = rest.slice(0, rest.search(/\n  \S/));
  const variables = [...block.matchAll(/\$\{([A-Z_]+)([^}]*)\}/g)];
  assert.ok(variables.length >= 5, 'the bridge variables were read');
  for (const [, name, modifier] of variables) assert.match(modifier, /^:-/, `${name} must have a default`);
  assert.match(block, /\n      SENSOR_INGEST_URL: http:\/\/gateway:8000\/functions\/v1\/ingest-sensor-readings\n/);
  assert.match(block, /\n    profiles: \["sensors"\]\n/);
  assert.doesNotMatch(block, /\n    (?:networks|ports|privileged):/);
});

test('the pooler registers only a database role that exists once it is turned on, and no install creates it by default', () => {
  const pooler = read('docker/volumes/pooler/pooler.exs');
  assert.deepEqual([...pooler.matchAll(/"db_user" => "([a-z_]+)"/g)].map(match => match[1]), ['pgbouncer']);
  // The role, schema and database are made by scripts/pooler.sh on (configure-pooler.sql), never at first start.
  assert.match(read('scripts/configure-pooler.sql'), /CREATE ROLE pgbouncer LOGIN/);
  assert.match(read('scripts/configure-pooler.sql'), /CREATE DATABASE _supabase/);
  assert.doesNotMatch((read('docker/volumes/db/roles.sql') + read('docker/volumes/db/00-bootstrap.sql')).replace(/--.*$/gm, ''), /pgbouncer|pooler|_supabase/i);
  const compose = read('docker/docker-compose.yml');
  assert.doesNotMatch(compose, /_supabase\.sql|pooler\.sql/);
  const db = compose.slice(compose.indexOf('\n  db:\n'), compose.indexOf('\n  # Connection pooler'));
  assert.doesNotMatch(db, /DB_PASSWORD_POOLER|SECRET_KEY_BASE|VAULT_ENC_KEY/, 'the db service needs no pooler value');
});

test('a fresh state has no pooler role value or secret, and Compose renders without them', { skip }, () => {
  const env = renderedComposeEnv();
  for (const name of ['DB_PASSWORD_POOLER', 'SECRET_KEY_BASE', 'VAULT_ENC_KEY']) assert.equal(name in env, false, `${name} is generated only by scripts/pooler.sh on`);
  assert.equal(env.POOLER_ENABLED, 'false');
  assert.ok(renderedCompose().services.supavisor, 'the pooler service is still defined (profile pooler)');
});

// TW-BE-002 (docs/CONTAINER_SECURITY.md, "Database passwords"): every value is
// searched for in the whole rendered definition of each service, environment,
// commands and health checks alike.
test('the superuser password reaches only db and supavisor; each login password only its service', { skip }, () => {
  const { services } = renderedCompose();
  const env = renderedComposeEnv();
  const holders = value => {
    assert.ok(value && value.length >= 16, 'the value was generated');
    return Object.entries(services).filter(([, definition]) => JSON.stringify(definition).includes(value)).map(([service]) => service).sort();
  };
  assert.deepEqual(holders(env.POSTGRES_PASSWORD), ['db', 'supavisor']);
  // db carries the two that exist before the migrations, for its first-start init script.
  assert.deepEqual(holders(env.DB_PASSWORD_AUTHENTICATOR), ['db', 'rest']);
  assert.deepEqual(holders(env.DB_PASSWORD_STORAGE), ['db', 'storage']);
  // The pooler's values exist only after `pooler.sh on`: then they reach supavisor alone (db no longer carries any).
  const on = renderCompose(text => `${text.replace(/^POOLER_ENABLED=.*$/m, 'POOLER_ENABLED=true')}DB_PASSWORD_POOLER=${'p'.repeat(64)}\nSECRET_KEY_BASE=${'s'.repeat(128)}\nVAULT_ENC_KEY=${'v'.repeat(32)}\n`);
  assert.equal(on.status, 0, on.stderr);
  const onServices = JSON.parse(on.stdout).services;
  for (const value of ['p'.repeat(64), 's'.repeat(128), 'v'.repeat(32)]) {
    assert.deepEqual(Object.entries(onServices).filter(([, definition]) => JSON.stringify(definition).includes(value)).map(([service]) => service), ['supavisor']);
  }
  assert.equal('DB_PASSWORD_MONITORING' in env, false, 'the monitoring login has no password (migration 107)');
  assert.equal('POSTGRES_PASSWORD' in services.supavisor.environment, false);
});

test('a state without a per-role value fails at compose config with a message, not at the first login', { skip }, () => {
  for (const name of ['DB_PASSWORD_AUTHENTICATOR', 'DB_PASSWORD_STORAGE']) {
    const result = renderCompose(text => text.replace(new RegExp(`^${name}=.*\n`, 'm'), ''));
    assert.notEqual(result.status, 0, `${name} missing still renders`);
    assert.match(result.stderr, /Run setup\.sh to generate the per-role database passwords/);
  }
});

test('the gateway looks its upstreams up through Docker\'s resolver at run time, so no search domain and no start-up lookup can hold it', { skip }, () => {
  // TW-BE-015: a lookup through the host's search domain took about 8 s (Kong's resolver, which needed `dns_search: "."`).
  // nginx asks its own resolver for the names in docker/nginx/api-http.conf (`resolve`), never getaddrinfo, and not at start,
  // so a gateway also starts while an upstream is not up yet. The names are plain service names.
  const { services } = topology();
  assert.equal(services.gateway.dns_search, undefined, 'nothing to override: nginx applies no search list');
  const http = read('docker/nginx/nginx.conf');
  assert.match(http, /^\s+resolver 127\.0\.0\.11 valid=5s ipv6=off;$/m);
  const upstreams = [...read('docker/nginx/api-http.conf').matchAll(/^\s+server (\S+) (\S+);$/gm)];
  assert.equal(upstreams.length, 3);
  for (const [, address, parameter] of upstreams) assert.equal(parameter, 'resolve', `${address} is looked up once at start`);
});

test('the renderer runs read-only with no capabilities, no ports and bounded memory', { skip }, () => {
  const { services } = renderedCompose();
  const renderer = services['pdf-renderer'];
  assert.equal(renderer.read_only, true);
  assert.deepEqual(renderer.cap_drop, ['ALL']);
  assert.deepEqual(renderer.security_opt, ['no-new-privileges:true']);
  assert.equal(renderer.ports, undefined);
  assert.equal(renderer.pids_limit, 512);
  assert.equal(renderer.mem_limit, renderer.memswap_limit, 'no swap beyond the memory limit');
  assert.equal(String(renderer.mem_limit), String(1536 * 1024 ** 2));
  assert.equal(renderer.stop_grace_period, '30s');
  assert.equal(renderer.restart, 'unless-stopped');
  assert.ok(renderer.build, 'the image is built locally, as every other service');
  assert.equal(renderer.tmpfs.some(entry => /^\/tmp(?::|$)/.test(entry) && /size=256m/.test(entry)), true);
  assert.equal(services.gotenberg, undefined, 'the old PDF service is gone');
});

test('WAREHOUSE_COMPOSE_EXTRA merges one more Compose file (CI pins the default network subnet this way) and refuses a bad path', { skip }, () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-compose-extra-'));
  const previous = process.env.WAREHOUSE_COMPOSE_EXTRA;
  try {
    const extra = join(scratch, 'subnet.yml');
    writeFileSync(extra, 'networks:\n  default:\n    ipam:\n      config:\n        - subnet: 10.233.245.0/24\n');
    process.env.WAREHOUSE_COMPOSE_EXTRA = extra;
    const merged = renderCompose();
    assert.equal(merged.status, 0, merged.stderr);
    assert.equal(JSON.parse(merged.stdout).networks.default.ipam.config[0].subnet, '10.233.245.0/24');
    process.env.WAREHOUSE_COMPOSE_EXTRA = 'relative.yml';
    const refused = renderCompose();
    assert.notEqual(refused.status, 0);
    assert.match(refused.stderr, /WAREHOUSE_COMPOSE_EXTRA must be the absolute path/);
  } finally {
    if (previous === undefined) delete process.env.WAREHOUSE_COMPOSE_EXTRA; else process.env.WAREHOUSE_COMPOSE_EXTRA = previous;
    rmSync(scratch, { recursive: true, force: true });
  }
});

// WH-109: printing out of the box (docs/PRINTING.md).
test('the print settings reach the functions container, and a state from before them still renders', { skip }, () => {
  const { services } = renderedCompose();
  const env = renderedComposeEnv();
  assert.equal(env.PRINTER_NAME, 'LQ1310_RAW');
  assert.match(env.PRINTBRIDGE_TOKEN, /^[0-9a-f]{64}$/, 'a fresh state holds a generated bridge token');
  const printing = Object.fromEntries(['PRINT_TRANSPORT', 'PRINTER_NAME', 'PRINTBRIDGE_URL', 'PRINTBRIDGE_TOKEN'].map(name => [name, services.functions.environment[name]]));
  assert.equal(printing.PRINT_TRANSPORT, env.PRINT_TRANSPORT);
  assert.equal(printing.PRINTER_NAME, 'LQ1310_RAW');
  assert.equal(printing.PRINTBRIDGE_TOKEN, env.PRINTBRIDGE_TOKEN);
  // The token reaches the functions container and no other service.
  const holders = Object.entries(services).filter(([, definition]) => JSON.stringify(definition).includes(env.PRINTBRIDGE_TOKEN)).map(([service]) => service);
  assert.deepEqual(holders, ['functions']);
  // A compose.env written before WH-109 has none of the print lines: it still renders, with cups and the default queue.
  const old = renderCompose(text => text.replace(/^(?:PRINT_TRANSPORT|PRINTER_NAME|PRINTER_URI|PRINTBRIDGE_[A-Z]+)=.*\n/gm, ''));
  assert.equal(old.status, 0, old.stderr);
  const functions = JSON.parse(old.stdout).services.functions.environment;
  assert.deepEqual([functions.PRINT_TRANSPORT, functions.PRINTER_NAME, functions.PRINTBRIDGE_URL, functions.PRINTBRIDGE_TOKEN], ['cups', 'LQ1310_RAW', '', '']);
});

test('the bridge address: a value in compose.env wins, otherwise compose.sh works it out at each command (never for cups)', { skip }, () => {
  const render = edit => {
    const result = renderCompose(edit);
    assert.equal(result.status, 0, result.stderr);
    return JSON.parse(result.stdout).services.functions.environment.PRINTBRIDGE_URL;
  };
  const set = (text, values) => Object.entries(values).reduce((acc, [name, value]) => acc.replace(new RegExp(`^${name}=.*$`, 'm'), `${name}=${value}`), text);
  assert.equal(render(text => set(text, { PRINT_TRANSPORT: 'bridge', PRINTBRIDGE_URL: 'http://192.0.2.7:6632' })), 'http://192.0.2.7:6632');
  assert.equal(render(text => set(text, { PRINT_TRANSPORT: 'cups' })), '', 'cups needs no bridge address');
  const worked = spawnSync('bash', [new URL('../scripts/print-bridge-url.sh', import.meta.url).pathname, '6632'], { encoding: 'utf8' }).stdout.trim();
  assert.equal(render(text => set(text, { PRINT_TRANSPORT: 'bridge', PRINTBRIDGE_URL: '' })), worked);
  if (worked) assert.match(worked, /^http:\/\/\d+\.\d+\.\d+\.\d+:6632$/);
});

test('the CUPS container: no published port, one USB bind, a healthcheck that needs the queue, the queue settings from compose.env', { skip }, () => {
  const { services } = renderedCompose();
  const cups = services.cups;
  assert.deepEqual(cups.profiles, ['printing']);
  assert.equal(cups.ports, undefined, 'the print server is not reachable from outside the compose networks');
  assert.equal(cups.devices, undefined, 'no devices: entry (Compose fails on a host without /dev/bus/usb)');
  const binds = cups.volumes.filter(volume => volume.type === 'bind').map(volume => volume.source).sort();
  assert.ok(binds.includes('/dev/bus/usb') && !binds.includes('/dev/usb'), JSON.stringify(binds));
  assert.equal(cups.environment.PRINTER_NAME, 'LQ1310_RAW');
  assert.equal(cups.environment.PRINTER_DRIVER, 'raw');
  assert.ok('PRINTER_URI' in cups.environment);
  assert.match(cups.healthcheck.test.join(' '), /lpstat -p/);
  assert.doesNotMatch(cups.healthcheck.test.join(' '), /curl/);
  assert.equal(cups.environment.PRINTBRIDGE_TOKEN, undefined);
});

test('the LAN signer is in profile lan, on the default and lan-hop networks, reaches PostgREST and the inner server and not the database', { skip }, () => {
  const { services, reaches, peers } = topology();
  assert.deepEqual(services['lan-signer'].profiles, ['lan']);
  assert.deepEqual(Object.keys(services['lan-signer'].networks).sort(), ['default', 'lan-hop']);
  assert.ok(reaches('lan-signer', 'rest'), 'lan-signer cannot resolve rest');
  assert.ok(!peers('lan-signer').includes('db'), 'lan-signer can reach the database');
  assert.deepEqual(services['gateway-lan'].networks['lan-hop'].aliases, ['gateway-lan-back']);
  assert.equal(services['lan-signer'].environment.LAN_SIGNER_UPSTREAM, 'http://gateway-lan-back:8081');
  assert.equal(services['lan-signer'].ports, undefined, 'the signer publishes nothing');
});

// WH-819: Compose does not compare what a mounted file holds, so the checksum of the one settings file of the pooler and of the printing service
// is part of the service's definition.
const SETTINGS_FILES = { supavisor: 'docker/volumes/pooler/pooler.exs', cups: 'docker/cups/config/cupsd.conf' };
const sha256 = text => createHash('sha256').update(text).digest('hex');

test('the pooler and the printing service carry the checksum of their settings file as a label, and no other service does', { skip }, () => {
  const { services } = renderedCompose();
  const labelled = Object.fromEntries(Object.entries(services).flatMap(([name, definition]) => {
    const value = definition.labels?.['warehouse.settings-file.sha256'];
    return value === undefined ? [] : [[name, value]];
  }));
  assert.deepEqual(labelled, { supavisor: sha256(read(SETTINGS_FILES.supavisor)), cups: sha256(read(SETTINGS_FILES.cups)) });
  for (const [service, path] of Object.entries(SETTINGS_FILES)) {
    assert.ok(services[service].volumes.some(volume => volume.source.endsWith(path.slice('docker'.length))), `${service} mounts ${path}`);
  }
});

test('each checksum follows its own file: a change moves that one value only, the same file gives the same value, a missing file does not stop compose.sh', () => {
  const scratch = mkdtempSync(join(tmpdir(), 'warehouse-settings-sum-'));
  try {
    // A copy of what compose.sh reads, so that the files can be changed; docker is a stand-in that prints the two values it was given.
    const checkout = join(scratch, 'checkout');
    cpSync(new URL('../scripts', import.meta.url).pathname, join(checkout, 'scripts'), { recursive: true });
    for (const path of Object.values(SETTINGS_FILES)) {
      mkdirSync(join(checkout, path, '..'), { recursive: true });
      writeFileSync(join(checkout, path), read(path));
    }
    const state = join(scratch, 'state');
    writeFileSync(join(scratch, 'provider.env'), 'SMS_PROVIDER=msg91\nMSG91_AUTH_KEY=isolated-no-delivery-key\nMSG91_TEMPLATE_ID=000000000000000000000001\nMSG91_PE_ID=1\nMSG91_SENDER_ID=CHECK\n', { mode: 0o600 });
    configure(new URL('..', import.meta.url).pathname, { stateDir: state, apiUrl: 'https://api.example.test', company: 'Acme', providerEnv: join(scratch, 'provider.env') });
    const bin = join(scratch, 'bin');
    mkdirSync(bin);
    writeFileSync(join(bin, 'docker'), '#!/bin/sh\n[ "$1" = compose ] || exit 0\nprintf \'%s\\n\' "supavisor=$WAREHOUSE_POOLER_SETTINGS_SUM" "cups=$WAREHOUSE_CUPS_SETTINGS_SUM"\n', { mode: 0o700 });
    const sums = () => {
      const run = spawnSync('bash', [join(checkout, 'scripts/compose.sh'), 'config'], { encoding: 'utf8', timeout: 30000,
        env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, WAREHOUSE_STATE_DIR: state, WAREHOUSE_POOLER_SETTINGS_SUM: 'from-the-shell', WAREHOUSE_CUPS_SETTINGS_SUM: 'from-the-shell' } });
      assert.equal(run.status, 0, run.stderr);
      return Object.fromEntries(run.stdout.trim().split('\n').map(line => line.split('=')));
    };
    const first = sums();
    assert.deepEqual(first, { supavisor: sha256(read(SETTINGS_FILES.supavisor)), cups: sha256(read(SETTINGS_FILES.cups)) });
    assert.deepEqual(sums(), first, 'the same files, the same values');
    appendFileSync(join(checkout, SETTINGS_FILES.supavisor), '# changed\n');
    const pooler = sums();
    assert.deepEqual(pooler, { supavisor: sha256(readFileSync(join(checkout, SETTINGS_FILES.supavisor))), cups: first.cups });
    assert.notEqual(pooler.supavisor, first.supavisor);
    appendFileSync(join(checkout, SETTINGS_FILES.cups), '# changed\n');
    const cups = sums();
    assert.deepEqual(cups, { supavisor: pooler.supavisor, cups: sha256(readFileSync(join(checkout, SETTINGS_FILES.cups))) });
    assert.notEqual(cups.cups, first.cups);
    rmSync(join(checkout, SETTINGS_FILES.supavisor));
    assert.deepEqual(sums(), { supavisor: '', cups: cups.cups });
    rmSync(join(checkout, SETTINGS_FILES.cups));
    assert.deepEqual(sums(), { supavisor: '', cups: '' });
  } finally { rmSync(scratch, { recursive: true, force: true }); }
});
