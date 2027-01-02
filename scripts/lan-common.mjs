// The LAN fallback, the parts every tool shares (scripts/lan.sh, doctor.mjs, watch.mjs, compose.sh through lan.mjs, configure.mjs):
// what an address, a range and a port must look like, what the host's interfaces are, and the lines an operator reads. Nothing
// here touches Docker, the network or a file except the two reads in readHostInterfaces.
//
// The LAN fallback is a second nginx listener on plain http on the host's own private address (docs/OPERATOR_INSTALL.md, "LAN
// fallback"). Owner decision of 2026-10-26: no certificate, so an address that is not private is refused everywhere: a phone would
// send its tokens to it in clear text.
import { readFileSync } from 'node:fs';
import { networkInterfaces } from 'node:os';

export const LAN_DEFAULT_PORT = '8080';
// The Compose service of the LAN fallback. It is expected while compose.env turns the fallback on, but a fault of it is a warning wherever the
// services are checked (watch.mjs runHealth), never a failure.
export const LAN_SERVICE = 'gateway-lan';

// 'a.b.c.d' -> [a, b, c, d], or null. No leading zeros ("010" would be read as octal by some tools) and no octet over 255.
export function parseIPv4(text) {
  const match = /^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$/.exec(String(text ?? ''));
  if (!match) return null;
  const parts = match.slice(1).map(Number);
  return parts.every(part => part <= 255) ? parts : null;
}
const asNumber = parts => ((parts[0] * 256 + parts[1]) * 256 + parts[2]) * 256 + parts[3];
const fromNumber = value => [Math.floor(value / 2 ** 24) % 256, Math.floor(value / 2 ** 16) % 256, Math.floor(value / 2 ** 8) % 256, value % 256];

// RFC 1918: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16. The shortest prefix a range may have inside each block.
function privateBlockPrefix(parts) {
  if (parts[0] === 10) return 8;
  if (parts[0] === 172 && parts[1] >= 16 && parts[1] <= 31) return 12;
  if (parts[0] === 192 && parts[1] === 168) return 16;
  return null;
}
export const isPrivateIPv4 = text => {
  const parts = parseIPv4(text);
  return parts !== null && privateBlockPrefix(parts) !== null;
};

// 'a.b.c.d/n' with the host bits cleared ('192.168.1.5/24' -> '192.168.1.0/24'), or null when the text is not a range.
export function normalizeCidr(text) {
  const match = /^([0-9.]+)\/(0|[1-9][0-9]?)$/.exec(String(text ?? ''));
  const parts = match && parseIPv4(match[1]);
  const prefix = match ? Number(match[2]) : NaN;
  if (!parts || prefix > 32) return null;
  const size = 2 ** (32 - prefix);
  return `${fromNumber(Math.floor(asNumber(parts) / size) * size).join('.')}/${prefix}`;
}
export function inCidr(address, cidr) {
  const parts = parseIPv4(address);
  const range = normalizeCidr(cidr);
  if (!parts || !range) return false;
  const [network, prefix] = range.split('/');
  const size = 2 ** (32 - Number(prefix));
  return Math.floor(asNumber(parts) / size) === Math.floor(asNumber(parseIPv4(network)) / size);
}

// The validators of the values lan.sh writes (the pattern of gatewayPortValue in configure.mjs, which re-exports them).
export function lanAddressValue(value) {
  if (!isPrivateIPv4(value)) {
    throw new Error(`${value === undefined || value === '' ? 'No address' : `"${value}"`} is not a private IPv4 address. The LAN address must be one of this host's own addresses in 10.x.x.x, 172.16-31.x.x or 192.168.x.x: phones send their access tokens to it in clear text, so a public address is never accepted.`);
  }
  return String(value);
}
export function lanCidrValue(value) {
  const cidr = normalizeCidr(value);
  const parts = cidr && parseIPv4(cidr.split('/')[0]);
  const shortest = parts && privateBlockPrefix(parts);
  if (!cidr || shortest === null || Number(cidr.split('/')[1]) < shortest) {
    throw new Error(`"${value ?? ''}" is not a private IPv4 range. Give the warehouse network such as 192.168.1.0/24, inside 10.0.0.0/8, 172.16.0.0/12 or 192.168.0.0/16.`);
  }
  return cidr;
}
export function lanPortValue(value) {
  if (!/^[0-9]{4,5}$/.test(String(value)) || Number(value) < 1024 || Number(value) > 65535) throw new Error('The LAN port must be a whole number from 1024 to 65535.');
  return String(Number(value));
}

// What compose.env says: on only when LAN_ENABLED is exactly true. An empty port is the default.
export function lanSettings(env) {
  return { enabled: env.LAN_ENABLED === 'true', ip: env.LAN_BIND_IP || '', port: env.LAN_HTTP_PORT || LAN_DEFAULT_PORT, cidr: env.LAN_CIDR || '' };
}
export const lanOrigin = settings => `http://${settings.ip}:${settings.port}`;
export const lanAddressLine = settings => `LAN address for the app: ${lanOrigin(settings)}`;
// What an operator is told about the host firewall (owner decision 5 of 2026-10-26, after the review of WS-L). There is no command to run: Docker
// puts its own FORWARD rules (DOCKER-USER, then DOCKER) in front of ufw's and accepts the traffic of a published port there, so ufw rules,
// incoming or routed, never see these packets and none is needed. The controls that count are the bind address and the allow-list of the LAN
// server. A host that must filter Docker-published traffic itself does it in the DOCKER-USER chain, where the packet has already been
// translated (its destination is the container, port 8080) so a rule has to name the original address and port with conntrack:
// dockerUserExample is that one line, for the default iptables firewall backend, and docs/CONTAINER_SECURITY.md carries it.
export const dockerUserExample = settings => `sudo iptables -I DOCKER-USER -p tcp -m conntrack --ctorigdst ${settings.ip} --ctorigdstport ${settings.port} ! -s ${settings.cidr} -j DROP`;
export function firewallNote(settings) {
  return [
    `Host firewall: nothing to add. ufw rules, incoming or routed, do not apply to a port that Docker publishes (Docker accepts that traffic before ufw sees it), so no ufw command is needed and none would have an effect. The controls are the bind address (the container is published on ${settings.ip} only) and the allow-list of the LAN server (${settings.cidr} only). A host that must filter Docker-published traffic itself does it in Docker's DOCKER-USER chain (docs/CONTAINER_SECURITY.md, "LAN fallback").`,
  ];
}

// ---------------------------------------------------------------- ranges that are too small or overlap another network
// The number of addresses in a range, or null when the text is not a range.
export function cidrSize(cidr) {
  const range = normalizeCidr(cidr);
  return range === null ? null : 2 ** (32 - Number(range.split('/')[1]));
}
// Whether two ranges share an address (one contains the start of the other).
export function cidrsOverlap(a, b) {
  const first = normalizeCidr(a);
  const second = normalizeCidr(b);
  if (first === null || second === null) return false;
  return inCidr(first.split('/')[0], second) || inCidr(second.split('/')[0], first);
}

// ---------------------------------------------------------------- the host's interfaces
// Each item: { name, address, prefix, cidr, defaultRoute }. `networks` has the shape of os.networkInterfaces(); `routeText` is
// /proc/net/route. IPv4 only, loopback left out.
function prefixOf(netmask) {
  const parts = parseIPv4(netmask);
  if (!parts) return null;
  return asNumber(parts).toString(2).replace(/0/g, '').length;
}
// The interface of the default route: the lowest metric among the routes that are up and have a gateway.
export function defaultRouteInterface(routeText) {
  let best = null;
  for (const line of String(routeText ?? '').split('\n').slice(1)) {
    const [name, destination, , flags, , , metric, mask] = line.trim().split(/\s+/);
    if (!name || destination !== '00000000' || mask !== '00000000') continue;
    if ((parseInt(flags, 16) & 0x3) !== 0x3) continue;
    if (best === null || Number(metric) < best.metric) best = { name, metric: Number(metric) };
  }
  return best?.name ?? null;
}
export function ipv4Addresses(networks, routeText = '') {
  const defaultName = defaultRouteInterface(routeText);
  const found = [];
  for (const [name, list] of Object.entries(networks ?? {})) {
    for (const entry of list ?? []) {
      if (entry.family !== 'IPv4' && entry.family !== 4) continue;
      if (entry.internal || !parseIPv4(entry.address)) continue;
      const prefix = prefixOf(entry.netmask);
      if (prefix === null) continue;
      found.push({ name, address: entry.address, prefix, cidr: normalizeCidr(`${entry.address}/${prefix}`), defaultRoute: name === defaultName });
    }
  }
  return found;
}
// The host's addresses. WAREHOUSE_LAN_INTERFACES (JSON, a list of { name, address, prefix, defaultRoute }) replaces the real ones for
// tests, as WAREHOUSE_IMAGE_SAVE_RESERVE does for the image reserve; it has no other use.
export function readHostInterfaces(env = process.env) {
  if (env.WAREHOUSE_LAN_INTERFACES) {
    return JSON.parse(env.WAREHOUSE_LAN_INTERFACES).map(item => ({ cidr: normalizeCidr(`${item.address}/${item.prefix}`), defaultRoute: false, ...item }));
  }
  let routes = '';
  try { routes = readFileSync('/proc/net/route', 'utf8'); } catch { /* not Linux, or not readable: no default route is known */ }
  return ipv4Addresses(networkInterfaces(), routes);
}
export const hostHasAddress = (interfaces, address) => interfaces.some(item => item.address === address);
export const describeAddresses = interfaces => (interfaces.length ? interfaces.map(item => `${item.address} on ${item.name}`).join(', ') : 'no IPv4 address');

// `auto`: the private address of the default-route interface. Returns the interface item, or throws with what to do.
export function autoInterface(interfaces) {
  const onDefault = interfaces.filter(item => item.defaultRoute);
  if (!onDefault.length) throw new Error(`There is no default route, so "auto" cannot pick the host's LAN address. This host has ${describeAddresses(interfaces)}; give the one on the warehouse network: bash scripts/lan.sh on <address>`);
  const usable = onDefault.find(item => isPrivateIPv4(item.address));
  if (!usable) throw new Error(`The interface of the default route (${onDefault[0].name}) has ${onDefault[0].address}, which is not a private address, so "auto" refuses it. Give the host's address on the warehouse network: bash scripts/lan.sh on <address>`);
  return usable;
}

// ---------------------------------------------------------------- COMPOSE_PROFILES and compose.env lines
export const profileList = text => String(text ?? '').split(',').map(item => item.trim()).filter(Boolean);
export function setEnvLine(text, key, value) {
  const line = new RegExp(`^${key}=.*$`, 'm');
  if (line.test(text)) return text.replace(line, () => `${key}=${value}`);
  return `${text}${text === '' || text.endsWith('\n') ? '' : '\n'}${key}=${value}\n`;
}
const removeEnvLine = (text, key) => text.replace(new RegExp(`^${key}=.*\\n?`, 'm'), '');
// The compose.env text with the LAN turned on: the four values, and `lan` added to COMPOSE_PROFILES beside whatever is there. It also
// clears the operator's off marker (LAN_OPERATOR_OFF, below): `lan.sh on` is the one thing that does.
export function lanOnText(text, { ip, port, cidr }, current = {}) {
  let result = removeEnvLine(text, 'LAN_OPERATOR_OFF');
  for (const [key, value] of Object.entries({ LAN_ENABLED: 'true', LAN_BIND_IP: ip, LAN_HTTP_PORT: port, LAN_CIDR: cidr })) result = setEnvLine(result, key, value);
  const profiles = profileList(current.COMPOSE_PROFILES);
  return setEnvLine(result, 'COMPOSE_PROFILES', (profiles.includes('lan') ? profiles : [...profiles, 'lan']).join(','));
}
// The name of the host's interface that had the address when `lan.sh on` succeeded, kept in this file of the state (not in compose.env):
// `lan.sh follow` reads it to find the new address of that same interface when the router gives the host another one (WH-700). `lan.sh off`
// removes it. Only a plain interface name is written or read.
export const LAN_INTERFACE_FILE = 'config/lan-interface';
export const INTERFACE_NAME = /^[A-Za-z0-9][A-Za-z0-9_.:@-]{0,31}$/;
export const lanInterfaceName = text => { const name = String(text ?? '').trim(); return INTERFACE_NAME.test(name) ? name : ''; };
// `lan.sh start` leaves this file when it did not start the listener because the host does not have the address: a gateway-lan that still runs then
// keeps the version it was made of, and the word "upgrading" if the API was closed at that moment. The checker and `lan.sh follow` start the
// listener when the file is there and the address is back (WH-824); the next start that succeeds, or `lan.sh off`, removes it.
export const LAN_START_PENDING_FILE = 'config/lan-start-pending';
// Turned off: the values go back to the defaults of .env.example (a line the file does not have is not added, but LAN_ENABLED is
// always written, so the state is explicit), and `lan` leaves COMPOSE_PROFILES, which is removed when nothing else is in it.
export function lanOffText(text, current = {}) {
  let result = setEnvLine(text, 'LAN_ENABLED', 'false');
  for (const [key, value] of Object.entries({ LAN_BIND_IP: '127.0.0.1', LAN_HTTP_PORT: LAN_DEFAULT_PORT, LAN_CIDR: '' })) {
    if (new RegExp(`^${key}=`, 'm').test(result)) result = setEnvLine(result, key, value);
  }
  const rest = profileList(current.COMPOSE_PROFILES).filter(item => item !== 'lan');
  return rest.length ? setEnvLine(result, 'COMPOSE_PROFILES', rest.join(',')) : removeEnvLine(result, 'COMPOSE_PROFILES');
}
// What `lan.sh off` writes: the text of lanOffText and LAN_OPERATOR_OFF=true, the record that the operator chose off. Setup and upgrade
// turn the fallback on by default (lanChoice) but never while this line is there; only `lan.sh on` removes it (lanOnText).
export const lanOperatorOffText = (text, current = {}) => setEnvLine(lanOffText(text, current), 'LAN_OPERATOR_OFF', 'true');

// ---------------------------------------------------------------- on by default (WH-700)
// Whether setup and upgrade may turn the fallback on by themselves, read from the raw compose.env text (readEnv drops the comment this
// needs). Returns 'on' (it is on: LAN_ENABLED=true), 'off' (the operator turned it off) or 'never' (nobody chose; turn it on).
// - LAN_OPERATOR_OFF=true: off, written by `lan.sh off` from this version on.
// - A compose.env of an older version has no marker, and both of its "off" states read LAN_ENABLED=false to readEnv. The line tells them
//   apart: configure.mjs copies the line of .env.example with its comment ("LAN_ENABLED=false   # true while the fallback is on; ...")
//   and never rewrites it, while every `lan.sh off` (setEnvLine, the same code since the fallback first shipped) replaces the whole line
//   with a bare LAN_ENABLED=false. So: no LAN_ENABLED line (a version before the fallback) or the line of .env.example as it was copied
//   is 'never'; a bare false, or any other value (a hand edit), is 'off'. Where it cannot be told, it stays off.
// The first LAN_ENABLED line counts, as for setEnvLine and the sed reads of the shell scripts.
const TEMPLATE_OFF_LINE = /^false\s+# true while the fallback is on\b/;
export function lanChoice(text) {
  const enabled = /^LAN_ENABLED=(.*)$/m.exec(String(text ?? ''));
  if (enabled && enabled[1] === 'true') return 'on';
  if (/^LAN_OPERATOR_OFF=true$/m.test(String(text ?? ''))) return 'off';
  if (!enabled || TEMPLATE_OFF_LINE.test(enabled[1])) return 'never';
  return 'off';
}

// When `lan.sh default` could not turn the fallback on (no usable private address, the port taken: spec step 2), it writes the reason to
// this file of the state; `lan.sh on` and `lan.sh off` remove it. doctor and the checker (watch.mjs, lan_default_failed) report it while the
// fallback is still off. `text` is the file's content, or null when there is none.
export const LAN_DEFAULT_FAILED_FILE = 'config/lan-default-failed';
export function lanDefaultFailure(text) {
  if (text === null || text === undefined) return null;
  const reason = String(text).replace(/[\r\n]+/g, ' ').trim().slice(0, 400) || 'no reason was recorded';
  return `The LAN fallback could not be turned on by default at setup or upgrade: ${reason} The public services are not affected. To try again: bash scripts/lan.sh on auto`;
}

// ---------------------------------------------------------------- the probe of the signer (WH-133)
// Every request a phone makes on the LAN path goes through lan-signer, which reads the session's warehouse network key with the service key.
// The two probes of the listener (get-public-config, GET /rest/v1/) need no signature, so they pass while lan-signer cannot read keys
// (the old service key after a rotation, PostgREST down), when every signed request of every phone would be refused. This sends the
// identity check a phone sends, with a key id no session has (the nil UUID) and a fixed challenge: the signer looks it up and answers 403
// `lan_key_unknown` when the lookup works. 503 `lan_key_lookup` is the fault; 502 `lan_signer_down` is gateway-lan's answer when lan-signer
// does not answer at all. Returns { ok: true } or { ok: false, text }.
export async function probeLanSigner(lan, fetchImpl = fetch) {
  const origin = lanOrigin(lan);
  let response;
  try {
    response = await fetchImpl(`${origin}/functions/v1/get-public-config`, {
      headers: { 'x-lan-key-id': '00000000-0000-0000-0000-000000000000', 'x-lan-challenge': '0'.repeat(64) },
      signal: AbortSignal.timeout(15000), redirect: 'error',
    });
  } catch (error) {
    return { ok: false, text: `${origin} does not answer the identity check from this host (${error.cause?.code ?? error.message}).` };
  }
  const body = typeof response.json === 'function' ? await response.json().catch(() => null) : null;
  const code = body && typeof body === 'object' ? body.code : undefined;
  if (response.status === 403 && code === 'lan_key_unknown') return { ok: true };
  const repair = 'Recreate it: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps lan-signer gateway-lan (or bash scripts/lan.sh on auto)';
  if (code === 'lan_key_lookup') return { ok: false, text: `the LAN signer (lan-signer) cannot read the warehouse network keys, usually because it holds the service key from before a key rotation, or the REST service is down: every phone's request on the LAN path is refused. ${repair}` };
  if (response.status === 502) return { ok: false, text: `the LAN signer (lan-signer) does not answer behind ${origin} (HTTP 502): every phone's request on the LAN path fails. Check: bash scripts/lan.sh status. ${repair}` };
  return { ok: false, text: `${origin} answered HTTP ${response.status}${code ? ` (${String(code)})` : ''} to the identity check instead of the signer's 403 lan_key_unknown: the listener does not check signatures as this release does. ${repair}` };
}

// WH-701: a phone that was told the network is encrypted sends nothing readable here any more, so while phones are told so the signer has to
// encrypt. Its key proof, asked without the two headers, is a 403 `lan_malformed`; a signer without the encryption does not know the address
// (`lan_not_signed`). Returns { ok: true } or { ok: false, text }.
export async function probeLanEncryption(lan, fetchImpl = fetch) {
  let code;
  try {
    const response = await fetchImpl(`${lanOrigin(lan)}/lan/2/proof`, { signal: AbortSignal.timeout(15000), redirect: 'error' });
    code = (await response.json().catch(() => null))?.code;
  } catch (error) { code = error.cause?.code ?? error.message; }
  if (code === 'lan_malformed') return { ok: true };
  return { ok: false, text: `phones are told that the warehouse network is encrypted, but the LAN signer does not encrypt (${lanOrigin(lan)}/lan/2/proof answered ${String(code ?? 'without a code')}): a phone that uses the encryption cannot work here while the internet is down. Run: bash scripts/lan.sh start` };
}

// ---------------------------------------------------------------- the probe of the key check
// The LAN listener must hold the same API keys as the rest of the installation. They are written into its configuration when it starts
// (docker/nginx/templates/http.conf.template, the map of the `apikey` header), so a container that was not recreated after rotate-keys.sh
// still holds the old ones and answers the gateway's 401 ("Unauthorized") to every REST request of every phone, while the probe of
// get-public-config, which has no key check, keeps passing. This sends the anon key of compose.env to the REST route the way a phone does
// (GET /rest/v1/ with the `apikey` header) and fails on that 401, and on a 5xx (the route does not reach PostgREST). Any other answer is
// PostgREST's own (its root is 404 while the OpenAPI document is off, PGRST_OPENAPI_MODE=disabled) or a pass. Returns { ok: true } or
// { ok: false, text }.
export async function probeLanKeys(lan, anonKey, fetchImpl = fetch) {
  const origin = lanOrigin(lan);
  if (!anonKey) return { ok: false, text: 'ANON_KEY is not set in config/compose.env, so the key check of the LAN listener cannot be tried.' };
  let response;
  try {
    response = await fetchImpl(`${origin}/rest/v1/`, { headers: { apikey: anonKey }, signal: AbortSignal.timeout(15000), redirect: 'error' });
  } catch (error) {
    return { ok: false, text: `${origin}/rest/v1/ does not answer from this host (${error.cause?.code ?? error.message}).` };
  }
  if (response.status === 401) {
    // The gateway's own refusal has one of its two fixed messages (docker/nginx/templates/http.conf.template); PostgREST's 401 has an error code.
    const body = typeof response.json === 'function' ? await response.json().catch(() => null) : null;
    if (body && typeof body === 'object' && body.code !== undefined) return { ok: false, text: `${origin}/rest/v1/ answered HTTP 401 from the REST service itself (${String(body.code)}): the LAN listener passes the key, but the REST service refuses the request.` };
    return { ok: false, text: `${origin}/rest/v1/ refuses the anon key of this installation (HTTP 401 from the gateway): the gateway-lan container holds other keys, usually the ones from before a key rotation. Every REST request of every phone would be refused on the LAN path. Recreate it: bash scripts/compose.sh --profile lan up -d --force-recreate --no-deps gateway-lan` };
  }
  if (response.status >= 500) return { ok: false, text: `${origin}/rest/v1/ answered HTTP ${response.status}: the LAN listener does not reach the REST service.` };
  return { ok: true };
}
