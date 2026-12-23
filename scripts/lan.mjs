// The LAN fallback: what scripts/lan.sh asks of Node, the doctor checks, and the guard scripts/compose.sh runs.
//
//   node scripts/lan.mjs stage ENV STAGED on [<address>|auto] [--cidr RANGE] [--port N]
//       checks the address, range and port, writes the new compose.env text to STAGED (mode 0600) and prints what it chose
//   node scripts/lan.mjs stage ENV STAGED off
//   node scripts/lan.mjs status ENV [CONTAINER_STATE]       prints whether the fallback is on and the address for the app
//   node scripts/lan.mjs announce ENV                       the lines `on` ends with (address, firewall, reservation)
//   node scripts/lan.mjs guard ENV                          prints COMPOSE_PROFILES=<list> when the LAN address is gone or not private
//   node scripts/lan.mjs default ENV                        what setup and upgrade do (WH-700): prints `on`, `start` or `keep`, and the
//                                                           reason for `keep` on stderr
//   node scripts/lan.mjs follow ENV                         what `lan.sh follow` does (WH-700, followPlan): prints `none`, `start`,
//                                                           `move <address> <range> <old address>` or `wait`, and the reason for `wait` on stderr
//   node scripts/lan.mjs interface ENV                      prints the name of the interface that has LAN_BIND_IP (for LAN_INTERFACE_FILE)
//
// The fallback is a second nginx listener on plain http on the host's own private address (docs/OPERATOR_INSTALL.md, "LAN
// fallback"). Everything it needs to know about the host's interfaces comes from lan-common.mjs.
import { existsSync, lstatSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { createServer } from 'node:net';
import { dirname, isAbsolute, resolve } from 'node:path';
import { isMain } from './is-main.mjs';
import { probe, projectPublishesPort, readEnv } from './doctor-common.mjs';
import {
  LAN_DEFAULT_FAILED_FILE, LAN_DEFAULT_PORT, LAN_INTERFACE_FILE, autoInterface, cidrSize, cidrsOverlap, describeAddresses, firewallNote, hostHasAddress, inCidr, isPrivateIPv4,
  lanAddressLine, lanAddressValue, lanChoice, lanCidrValue, lanDefaultFailure, lanOnText, lanOperatorOffText, lanOrigin, lanPortValue, lanSettings,
  lanInterfaceName, probeLanEncryption, probeLanKeys, probeLanSigner, profileList, readHostInterfaces,
} from './lan-common.mjs';
import { STATEMENT_FILE, encryptionStatus } from './lan-encryption.mjs';
import { isWslHost } from './wsl-host.mjs';
import { cloudHost } from './cloud-host.mjs';

// ---------------------------------------------------------------- turning it on
// Whether address:port is free on this host (a connect-free test: try to bind it). Only "in use" and "not allowed" count as taken;
// another failure (the address is not on this host, which the caller has checked) is left to Docker to report.
export const addressFree = (address, port) => new Promise(done => {
  const server = createServer();
  server.once('error', error => done(!['EADDRINUSE', 'EACCES'].includes(error.code)));
  server.listen(Number(port), address, () => server.close(() => done(true)));
});

// What `lan.sh on` decides, from the compose.env values, the arguments and the host. Throws with a message the operator can act on.
// `free` and `publishes` are replaceable for tests. Returns { ip, port, cidr, interface }.
export async function planOn(env, args, { interfaces = readHostInterfaces(), free = addressFree, publishes = projectPublishesPort } = {}) {
  const usage = 'Usage: bash scripts/lan.sh on [<address>|auto] [--cidr <range>] [--port <n>]';
  let wanted;
  let cidrArg;
  let portArg;
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === '--cidr' || args[i] === '--port') {
      if (args[i + 1] === undefined || args[i + 1].startsWith('--')) throw new Error(`${args[i]} needs a value. ${usage}`);
      if (args[i] === '--cidr') cidrArg = args[i + 1]; else portArg = args[i + 1];
      i += 1;
    } else if (args[i].startsWith('--')) throw new Error(`Unknown option ${args[i]}. ${usage}`);
    else if (wanted === undefined) wanted = args[i];
    else throw new Error(`Give one address (or auto). ${usage}`);
  }
  wanted ??= 'auto';
  const found = wanted === 'auto' ? autoInterface(interfaces) : null;
  const ip = found ? found.address : lanAddressValue(wanted);
  const own = found ?? interfaces.find(item => item.address === ip);
  if (!own) throw new Error(`${ip} is not an address of this host (it has ${describeAddresses(interfaces)}). The container can only publish on an address the host has.`);
  // The range that may connect: given, or the network of the interface. It has to contain the host itself: the checks (and
  // phones on the same network) arrive from inside it.
  const cidr = cidrArg !== undefined ? lanCidrValue(cidrArg) : lanCidrValue(own.cidr);
  if (!inCidr(ip, cidr)) throw new Error(`The range ${cidr} does not contain the host's own address ${ip}; the host could not check its own LAN listener. Give the range of the warehouse network.`);
  // The port: given, else the one already set (a rerun keeps it), else 8080.
  const port = lanPortValue(portArg ?? (env.LAN_HTTP_PORT || LAN_DEFAULT_PORT));
  if (!(await free(ip, port)) && !publishes(env.WAREHOUSE_PROJECT_NAME, Number(port))) {
    throw new Error(`${ip}:${port} is already in use by another program on this host; choose another port with --port.`);
  }
  return { ip, port, cidr, interface: own.name };
}

function privateFile(path) {
  const st = lstatSync(path, { throwIfNoEntry: false });
  if (!st?.isFile() || st.uid !== process.getuid() || (st.mode & 0o077)) throw new Error('Private configuration must be an owned regular file with mode 0600.');
}
// A copy of compose.env with the switch applied, next to it; scripts/lan.sh renames it over compose.env when the service is up.
export function stageLanEnv(envPath, stagedPath, text) {
  if (!isAbsolute(envPath) || !isAbsolute(stagedPath)) throw new Error('Configuration paths must be absolute.');
  if (dirname(resolve(stagedPath)) !== dirname(resolve(envPath)) || resolve(stagedPath) === resolve(envPath)) throw new Error('Staged configuration must be a different file in the compose.env directory.');
  rmSync(stagedPath, { force: true });
  writeFileSync(stagedPath, text, { mode: 0o600, flag: 'wx' });
}

// ---------------------------------------------------------------- reading it back
// The lines `status` and `on` print. `container` is what the caller read from Compose ("running healthy"), or empty.
// `text` is the raw compose.env (lanChoice needs it) and `defaultFailed` the content of LAN_DEFAULT_FAILED_FILE, or null; both only change the
// line printed while the fallback is off.
// `hostReason`: why setup and upgrade leave the fallback off on this host (hostLeftOffReason), or null.
export function statusLines(env, { interfaces = readHostInterfaces(), container = '', text = null, defaultFailed = null, hostReason = null } = {}) {
  const lan = lanSettings(env);
  if (!lan.enabled) {
    if (text !== null && lanChoice(text) === 'off') return [`LAN fallback is off: it was turned off on this server (bash scripts/lan.sh off), so setup and upgrade leave it off. Turn it on with: bash scripts/lan.sh on auto`];
    if (hostReason) return ['LAN fallback is off.', hostReason];
    const failed = lanDefaultFailure(defaultFailed);
    return failed ? ['LAN fallback is off.', failed] : ['LAN fallback is off. Turn it on with: bash scripts/lan.sh on auto'];
  }
  const lines = [lanAddressLine(lan), `Allowed clients: ${lan.cidr || '(none set)'}; published on ${lan.ip}:${lan.port} only.`];
  if (!hostHasAddress(interfaces, lan.ip)) {
    lines.push(`WARNING: this host no longer has ${lan.ip} (it has ${describeAddresses(interfaces)}). The router gave it another address, so phones cannot reach the fallback and the service is not started. Run: bash scripts/lan.sh on auto (then reserve the address in the router) and open the app once on the internet so it learns the new address.`);
  } else {
    const own = interfaces.find(item => item.address === lan.ip);
    lines.push(`Interface: ${own.name} has ${lan.ip}.`);
  }
  lines.push(`Container gateway-lan: ${container.trim() || 'not found (is the stack started?)'}`);
  return lines;
}
// A range with fewer than 4 addresses (a /31 or /32: the interface of the host is a point-to-point link, or --cidr named one address) holds the
// host and at most one other device: no phone on a Wi-Fi network can be inside it.
export const smallRangeWarning = cidr => `The allowed range ${cidr} holds fewer than 4 addresses, so no phone on the warehouse Wi-Fi can be inside it and every phone would be refused (HTTP 403). Give the range of the warehouse network: bash scripts/lan.sh on <address> --cidr <range>`;
export const announceLines = (env, { encrypted = false } = {}) => {
  const lan = lanSettings(env);
  const readable = encrypted
    ? 'What an app that supports it sends there is encrypted; an older app sends its tokens across the Wi-Fi unencrypted while it uses the address'
    : 'Plain http: tokens cross the Wi-Fi unencrypted while it is in use';
  const small = cidrSize(lan.cidr) !== null && cidrSize(lan.cidr) < 4;
  return [
    lanAddressLine(lan),
    'The app that uses this address ships separately and is not released yet: until a version that has the fallback is installed on the phones, turning it on only opens the listener.',
    `Allowed clients: ${lan.cidr}. Once the app has it, phones use this address only when the public address fails; sign-in still needs the internet, except that an administrator can sign in over it with a break-glass code (docs/OPERATOR_INSTALL.md, "Break-glass administrator sign-in"). ${readable} (docs/CONTAINER_SECURITY.md, "LAN fallback").`,
    ...(small ? [`WARNING: ${smallRangeWarning(lan.cidr)}`] : []),
    `Check one phone: on the warehouse Wi-Fi its address (Wi-Fi settings, the network's details) must be inside ${lan.cidr}. A phone outside it is answered 403 and does not reach the server; doctor cannot see that, it connects from this host. Do not forward port ${lan.port} on the router.`,
    ...firewallNote(lan),
    'Reserve this address for the host in the router (DHCP reservation). If it changes, run bash scripts/lan.sh on auto again and let the phones connect once over the internet to learn the new address.',
  ];
};

// ---------------------------------------------------------------- on by default (WH-700)
// What setup and upgrade do with the fallback (scripts/lan.sh default). Returns { action, reason }: 'start' when it is on (start it as
// before); 'on' when nobody chose (turn it on); 'keep' with the reason when it stays off: the operator turned it off, the host is a
// rented cloud machine (below), or the host is Windows (WSL2), where the address the server has is one no phone on the warehouse Wi-Fi
// reaches (under the default NAT networking; the mirrored mode cannot be told apart reliably, so every WSL host is left out). An address switched on by hand on either stays on ('start').
export const LAN_OFF_KEPT = 'The LAN fallback stays off: it was turned off on this server. To turn it on: bash scripts/lan.sh on auto';
export const LAN_WSL_LEFT_OFF = 'The LAN fallback is not turned on: this server runs in Windows (WSL2), where phones on the warehouse Wi-Fi cannot reach the address it has. Working without internet needs a Linux server (docs/OPERATOR_INSTALL.md).';
// A rented cloud or VPS machine (scripts/cloud-host.mjs, spec step 2a-1): its private address is the provider's network, which no phone of
// the warehouse is on, and the plain-http listener would be open to that network. `cloud` is cloudHostSignal's { provider, signal }.
export const lanCloudLeftOff = cloud => `The LAN fallback is not turned on: this server looks like a rented ${cloud.provider} machine (${cloud.signal}), whose private address is the provider's network, not a warehouse network: no phone reaches it, and the plain-http listener would be open to that network. If this server really is on the warehouse network, turn it on with: bash scripts/lan.sh on <its address on that network> (or on auto)`;
export function defaultAction(text, { wsl = false, cloud = null } = {}) {
  const choice = lanChoice(text);
  if (choice === 'on') return { action: 'start' };
  if (choice === 'off') return { action: 'keep', reason: LAN_OFF_KEPT };
  if (wsl) return { action: 'keep', reason: LAN_WSL_LEFT_OFF };
  if (cloud) return { action: 'keep', reason: lanCloudLeftOff(cloud) };
  return { action: 'on' };
}
// Why setup and upgrade leave the fallback off on this host (Windows, or a rented cloud machine), or null; read from the machine only.
// For `default`, `status` and doctor alike.
export function hostLeftOffReason(env = process.env, readText = file => readFileSync(file, 'utf8')) {
  if (isWslHost(env, readText)) return LAN_WSL_LEFT_OFF;
  const cloud = cloudHost(env, readText);
  return cloud ? lanCloudLeftOff(cloud) : null;
}

// ---------------------------------------------------------------- following a changed address (WH-700)
// What `lan.sh follow` does, run by the 5-minute checker (watch.mjs, lanFollow). Returns { action } with action:
// - 'none': the fallback is off;
// - 'start': the host has the address (the listener may simply not be up yet: a power cut where the router answered late);
// - 'move' with { ip, cidr, from }: the host lost the address and the new one is known without guessing;
// - 'wait' with { reason }: it lost it and the new one is not known (yet).
// The new address is the private IPv4 address of the interface `lan.sh on` recorded (`name`, LAN_INTERFACE_FILE). With several on it, the
// one inside LAN_CIDR; with none, wait (it may still be asking the router). With no name recorded (turned on before this version): the one
// address of this host inside LAN_CIDR. Anything else is not guessed. Only a private address is ever chosen (planOn checks it again). The range stays
// LAN_CIDR when the new address is inside it, else it is the network of the interface, as `lan.sh on <address>` would choose.
export function followPlan(env, interfaces, name = '') {
  const lan = lanSettings(env);
  if (!lan.enabled) return { action: 'none' };
  if (hostHasAddress(interfaces, lan.ip)) return { action: 'start' };
  const inRange = item => Boolean(lan.cidr) && inCidr(item.address, lan.cidr);
  const rerun = 'Run: bash scripts/lan.sh on <address> (or on auto) with the address on the warehouse network.';
  let picked;
  if (name) {
    const own = interfaces.filter(item => item.name === name && isPrivateIPv4(item.address));
    if (!own.length) return { action: 'wait', reason: `The interface ${name} of the LAN fallback has no private IPv4 address now (this host has ${describeAddresses(interfaces)}); it may still be waiting for the router, so the checker tries again at its next run.` };
    const inside = own.length === 1 ? own : own.filter(inRange);
    if (inside.length !== 1) return { action: 'wait', reason: `The interface ${name} has several private addresses (${own.map(item => item.address).join(', ')}) and the checker cannot tell which one is the warehouse network's, so it does not guess. ${rerun}` };
    [picked] = inside;
  } else {
    const inside = interfaces.filter(item => isPrivateIPv4(item.address) && inRange(item));
    if (inside.length !== 1) {
      return { action: 'wait', reason: `${inside.length ? `Several addresses of this host are` : 'No address of this host is'} inside the warehouse network ${lan.cidr || '(LAN_CIDR is not set)'} and the interface was not recorded (the fallback was turned on before this version), so the checker does not guess (this host has ${describeAddresses(interfaces)}). ${rerun}` };
    }
    [picked] = inside;
  }
  let cidr;
  try { cidr = lanCidrValue(inRange(picked) ? lan.cidr : picked.cidr); } catch (error) { return { action: 'wait', reason: error.message }; }
  return { action: 'move', ip: picked.address, cidr, from: lan.ip };
}

// ---------------------------------------------------------------- the guard of scripts/compose.sh
// COMPOSE_PROFILES=lan in compose.env makes every `compose up` start the gateway-lan service, which publishes LAN_BIND_IP. Two things
// keep the profile out of a command (compose.sh sets the replacement list for that one command and prints the reason on stderr):
// the host no longer has the address (the router gave it another; Docker cannot start the container, and one container that fails to
// start can stop `up` for the services beside it, which are the public ones), or the address is not a private one (a hand-edited
// 0.0.0.0 or a public address would put plain http on the internet). Loopback, the default while the fallback is off, is fine.
// Returns null (leave the profiles as they are) or { profiles, reason }.
export function guardProfiles(env, interfaces) {
  const profiles = profileList(env.COMPOSE_PROFILES);
  if (!profiles.includes('lan')) return null;
  const ip = env.LAN_BIND_IP || '127.0.0.1';
  const without = profiles.filter(item => item !== 'lan').join(',');
  if (ip === '127.0.0.1') return null;
  if (!isPrivateIPv4(ip)) return { profiles: without, reason: `LAN_BIND_IP is "${ip}", which is not a private IPv4 address, so the gateway-lan service is left out of this command (it would put plain http on that address). Run: bash scripts/lan.sh on auto` };
  if (!lanSettings(env).enabled || hostHasAddress(interfaces, ip)) return null;
  return { profiles: without, reason: `this host no longer has ${ip}, so the gateway-lan service is left out of this command (the public gateway is not affected). Run: bash scripts/lan.sh on auto` };
}

// ---------------------------------------------------------------- the doctor checks
// Published ports of the gateway-lan container, as `docker ps` prints them ("192.168.1.52:8080->8080/tcp, [::]:8080->8080/tcp").
export function lanPublishers(project, run = probe) {
  const listed = run('docker', ['ps', '--filter', `label=com.docker.compose.project=${project}`, '--filter', 'label=com.docker.compose.service=gateway-lan', '--format', '{{.Ports}}']);
  if (!listed.ok) return null;
  const published = [];
  for (const entry of listed.output.split(/[\r\n]+/).flatMap(line => line.split(','))) {
    const match = /^\s*(\[[0-9a-f:]*\]|[0-9.]+):(\d+)(?:-\d+)?->(\d+)/i.exec(entry);
    if (match) published.push({ host: match[1], port: Number(match[2]), target: Number(match[3]) });
  }
  return published;
}

// What Docker does with the source address of a connection to a published port decides what the allow-list and the per-phone limits see
// (docs/CONTAINER_SECURITY.md, "LAN fallback", "The source address"). The supported baseline is a rootful Docker Engine with its iptables
// rules, where a phone's packets keep their source. Returns warning texts for what can be read cheaply: rootless Docker and Docker Desktop
// (`docker info`), `"iptables": false` in the daemon configuration, and a LAN_CIDR that overlaps one of this installation's Docker networks
// (a connection that Docker re-addresses to its bridge would then look like a phone inside the range). The userland proxy is not listed
// in `docker info` and does not change the source address of forwarded phone traffic, so it is not checked.
export function dockerSourceWarnings(env, { run = probe, readText = path => { try { return readFileSync(path, 'utf8'); } catch { return ''; } } } = {}) {
  const warnings = [];
  const lan = lanSettings(env);
  const info = run('docker', ['info', '--format', '{{json .SecurityOptions}} {{.OperatingSystem}}']);
  if (info.ok && /name=rootless|Docker Desktop/i.test(info.output)) {
    warnings.push('Docker runs rootless or as Docker Desktop. A phone\'s connection can then reach the container from Docker\'s own address instead of the phone\'s, so the allow-list refuses every phone, or (if LAN_CIDR overlaps Docker\'s networks) lets every device in and gives them one rate-limit bucket. This installation assumes a rootful Docker Engine with its iptables rules (docs/CONTAINER_SECURITY.md, "LAN fallback").');
  }
  try {
    if (JSON.parse(readText('/etc/docker/daemon.json') || '{}').iptables === false) {
      warnings.push('/etc/docker/daemon.json sets "iptables": false. Docker then does not forward published ports by address translation, and a phone\'s connection reaches the container from Docker\'s own address: the allow-list would refuse every phone (docs/CONTAINER_SECURITY.md, "LAN fallback").');
    }
  } catch { /* an unreadable or odd daemon.json says nothing about this */ }
  const listed = run('docker', ['network', 'ls', '-q', '--filter', `label=com.docker.compose.project=${env.WAREHOUSE_PROJECT_NAME}`]);
  const ids = listed.ok ? listed.output.split(/\s+/).filter(id => /^[0-9a-f]{6,64}$/.test(id)) : [];
  if (ids.length) {
    const nets = run('docker', ['network', 'inspect', '--format', '{{.Name}} {{range .IPAM.Config}}{{.Subnet}} {{end}}', ...ids]);
    for (const line of nets.ok ? nets.output.split(/[\r\n]+/) : []) {
      const [name, ...subnets] = line.trim().split(/\s+/);
      const clash = subnets.find(subnet => cidrsOverlap(subnet, lan.cidr));
      if (name && clash) {
        warnings.push(`LAN_CIDR ${lan.cidr} overlaps the Docker network ${name} (${clash}) of this installation. A connection that Docker re-addresses to its bridge would look like a phone inside the range: every device could be let in and share one rate-limit bucket. Give the real warehouse network (bash scripts/lan.sh on <address> --cidr <range>) or move Docker's address pools (default-address-pools in /etc/docker/daemon.json).`);
      }
    }
  }
  return warnings;
}

// WH-701: the administrator sign-in code of an outage (scripts/break-glass-admin.sh) is a QR code for a phone that has not this server's key yet.
export const QRENCODE_MISSING = 'qrencode is not installed (sudo apt install qrencode), so scripts/break-glass-admin.sh cannot show its QR code. It cannot be installed in an outage: only a phone that has used this facility over the internet since the server\'s last upgrade can then type an administrator sign-in code while the internet is down.';

// The checks of `doctor` while the fallback is on. Returns [{ level: 'fail' | 'warn' | 'info', text }]. `fetch`, `run`, `readText` and
// `interfaces` are replaceable for tests; `instanceId` is the manifest's; `state` is the state directory, for the checks of the encryption.
export async function lanChecks(env, { instanceId, state, interfaces = readHostInterfaces(), run = probe, fetchImpl = fetch, readText } = {}) {
  const lan = lanSettings(env);
  if (!lan.enabled) return [];
  const out = [];
  const fail = text => out.push({ level: 'fail', text });
  const warn = text => out.push({ level: 'warn', text });
  const rerun = 'Run: bash scripts/lan.sh on auto';
  if (!isPrivateIPv4(lan.ip)) {
    fail(`LAN_BIND_IP is "${lan.ip}", not a private IPv4 address. ${rerun}`);
    return out;
  }
  if (!/^[0-9]{4,5}$/.test(lan.port) || Number(lan.port) < 1024 || Number(lan.port) > 65535) fail(`LAN_HTTP_PORT is "${lan.port}", not a port from 1024 to 65535. ${rerun}`);
  let cidrOk = false;
  try { lanCidrValue(lan.cidr); cidrOk = true; } catch { fail(`LAN_CIDR is "${lan.cidr}", not a private IPv4 range: the gateway-lan container refuses to start. ${rerun}`); }
  if (cidrOk && !inCidr(lan.ip, lan.cidr)) fail(`LAN_CIDR ${lan.cidr} does not contain LAN_BIND_IP ${lan.ip}. ${rerun}`);
  if (!hostHasAddress(interfaces, lan.ip)) {
    fail(`LAN_BIND_IP ${lan.ip} is not an address of this host (it has ${describeAddresses(interfaces)}): the router gave the host another address, so the LAN fallback cannot start and phones that saved ${lanOrigin(lan)} cannot use it. ${rerun}, reserve the address in the router, and let each phone connect once over the internet to learn the new one.`);
    return out;
  }
  // The host's own address is always inside the range (lan.sh insists), so the checks below, which connect from this host, pass for any
  // range that holds it. What they cannot see is a range that no phone is in: one with fewer than 4 addresses, or a Wi-Fi on another subnet.
  if (cidrOk && cidrSize(lan.cidr) < 4) warn(smallRangeWarning(lan.cidr));
  if (cidrOk) for (const text of dockerSourceWarnings(env, { run, ...(readText ? { readText } : {}) })) warn(text);
  if (!profileList(env.COMPOSE_PROFILES).includes('lan')) {
    fail(`LAN_ENABLED is true but COMPOSE_PROFILES in config/compose.env does not include lan, so start.sh and the boot unit do not start the gateway-lan service. ${rerun}`);
  }
  const publishers = lanPublishers(env.WAREHOUSE_PROJECT_NAME, run);
  if (publishers === null) warn('The published port of gateway-lan could not be read (docker ps failed).');
  else if (!publishers.length) fail(`The gateway-lan container is not running (nothing publishes ${lan.ip}:${lan.port}). Check: bash scripts/lan.sh status`);
  else {
    const stray = publishers.filter(item => item.host !== lan.ip || item.port !== Number(lan.port));
    if (stray.length) fail(`gateway-lan is published on ${stray.map(item => `${item.host}:${item.port}`).join(', ')}, not only on ${lan.ip}:${lan.port}: it would be reachable from other networks. Run bash scripts/lan.sh off and then ${rerun}.`);
  }
  // The listener itself, from the host, the way a phone on the network reaches it: the plain-http address answers the public
  // configuration, as this installation, with the header that says the LAN path answered.
  let answers = false;
  try {
    const response = await fetchImpl(`${lanOrigin(lan)}/functions/v1/get-public-config`, { signal: AbortSignal.timeout(15000), redirect: 'error' });
    if (!response.ok) fail(`${lanOrigin(lan)} answered HTTP ${response.status} to get-public-config${response.status === 403 ? ' (refused by the allow-list: LAN_CIDR does not include the address the host connects from)' : response.status === 502 ? ' (the LAN signer, lan-signer, does not answer: bash scripts/lan.sh status)' : ''}.`);
    else {
      const json = await response.json();
      if (json.success !== true || (instanceId && json.data?.instanceId !== instanceId)) fail(`${lanOrigin(lan)} answers, but not as this installation (instanceId differs).`);
      else if (response.headers.get('x-warehouse-path') !== 'lan') fail(`${lanOrigin(lan)} answers without the header X-Warehouse-Path: lan, so it is not the gateway-lan listener.`);
      else answers = true;
    }
  } catch (error) {
    fail(`${lanOrigin(lan)} does not answer from this host (${error.cause?.code ?? error.message}).`);
  }
  // get-public-config has no key check, so the probe above passes with keys the installation no longer has. This one has: a REST request with
  // the anon key of compose.env must not be answered with the gateway's own 401 (H1 of the review of WS-L: after rotate-keys.sh, a container
  // that was not recreated refuses every REST request of every phone while the probe above is still green).
  if (answers) {
    const keys = await probeLanKeys(lan, env.ANON_KEY, fetchImpl);
    if (!keys.ok) fail(keys.text);
    // WH-133: the two probes above need no signature; this one shows that the signer can read keys, which every phone's request needs.
    const signer = await probeLanSigner(lan, fetchImpl);
    if (!signer.ok) fail(signer.text);
    else if (state) {
      // WH-701. Not encrypted is a warning: phones are not told that it is, and the listener serves them signed, as before.
      const encryption = encryptionStatus(state);
      if (encryption.state === 'fault') warn(encryption.text);
      if (encryption.state === 'on') {
        const sealed = await probeLanEncryption(lan, fetchImpl);
        if (!sealed.ok) fail(sealed.text);
        if (!run('bash', ['-c', 'command -v qrencode']).ok) warn(QRENCODE_MISSING);
      }
    }
  }
  return out;
}

// ---------------------------------------------------------------- command line
const USAGE = `Usage: node scripts/lan.mjs stage ENV STAGED on [<address>|auto] [--cidr RANGE] [--port N]
       node scripts/lan.mjs stage ENV STAGED off
       node scripts/lan.mjs status ENV [CONTAINER_STATE]
       node scripts/lan.mjs announce ENV
       node scripts/lan.mjs guard ENV
       node scripts/lan.mjs default ENV
       node scripts/lan.mjs follow ENV
       node scripts/lan.mjs interface ENV`;

if (isMain(import.meta.url)) {
  try {
    const [command, ...rest] = process.argv.slice(2);
    const envFile = path => { if (!path || !isAbsolute(path)) throw new Error(USAGE); privateFile(path); return path; };
    if (command === 'stage' && rest.length >= 3 && rest[2] === 'on') {
      const path = envFile(rest[0]);
      const env = readEnv(path);
      const plan = await planOn(env, rest.slice(3));
      stageLanEnv(path, rest[1], lanOnText(readFileSync(path, 'utf8'), plan, env));
      console.log(`LAN fallback: ${plan.ip}:${plan.port} on ${plan.interface}, allowing ${plan.cidr}`);
    } else if (command === 'stage' && rest.length === 3 && rest[2] === 'off') {
      const path = envFile(rest[0]);
      stageLanEnv(path, rest[1], lanOperatorOffText(readFileSync(path, 'utf8'), readEnv(path)));
    } else if (command === 'status' && rest.length >= 1 && rest.length <= 2) {
      const path = envFile(rest[0]);
      let defaultFailed = null;
      try { defaultFailed = readFileSync(resolve(dirname(path), '..', LAN_DEFAULT_FAILED_FILE), 'utf8'); } catch { /* none recorded */ }
      console.log(statusLines(readEnv(path), { container: rest[1] ?? '', text: readFileSync(path, 'utf8'), defaultFailed, hostReason: hostLeftOffReason() }).join('\n'));
    } else if (command === 'follow' && rest.length === 1) {
      const path = envFile(rest[0]);
      let name = '';
      try { name = lanInterfaceName(readFileSync(resolve(dirname(path), '..', LAN_INTERFACE_FILE), 'utf8')); } catch { /* not recorded */ }
      const plan = followPlan(readEnv(path), readHostInterfaces(), name);
      if (plan.reason) console.error(plan.reason);
      console.log(plan.action === 'move' ? `move ${plan.ip} ${plan.cidr} ${plan.from}` : plan.action);
    } else if (command === 'announce' && rest.length === 1) {
      const path = envFile(rest[0]);
      console.log(announceLines(readEnv(path), { encrypted: existsSync(resolve(dirname(path), '..', STATEMENT_FILE)) }).join('\n'));
    } else if (command === 'guard' && rest.length === 1) {
      const env = readEnv(envFile(rest[0]));
      const decision = guardProfiles(env, readHostInterfaces());
      if (decision !== null) {
        console.error(`LAN fallback: ${decision.reason}`);
        console.log(`COMPOSE_PROFILES=${decision.profiles}`);
      }
    } else if (command === 'interface' && rest.length === 1) {
      // After a successful `lan.sh on`: the name of the interface that has LAN_BIND_IP, for LAN_INTERFACE_FILE; nothing when it is not plain.
      const lan = lanSettings(readEnv(envFile(rest[0])));
      const own = readHostInterfaces().find(item => item.address === lan.ip);
      if (own && lanInterfaceName(own.name)) console.log(own.name);
    } else if (command === 'default' && rest.length === 1) {
      const readText = file => readFileSync(file, 'utf8');
      const decision = defaultAction(readFileSync(envFile(rest[0]), 'utf8'), { wsl: isWslHost(process.env, readText), cloud: cloudHost(process.env, readText) });
      if (decision.reason) console.error(decision.reason);
      console.log(decision.action);
    } else throw new Error(USAGE);
  } catch (error) { console.error(`LAN: ${error.message}`); process.exitCode = 1; }
}
