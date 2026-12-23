// The Deno entry of the LAN signer (WH-133), run by the edge runtime of the `functions` image as its main service
// (docker-compose.yml, service lan-signer: `start --main-service /home/deno/lan-signer`). Everything else is in signer.ts.
import { UUID, createSigner, fromHex, toHex } from './signer.ts';
import type { SignerDeps } from './signer.ts';
import { importServerKey } from './server-key.ts';

// The replay mark (WH-700, spec step 2c) lives in the lan-signer-state volume (docker-compose.yml), so a restart keeps it. Replaced
// whole: written to a new file, flushed to the disk, then renamed over the old one, so a power cut leaves the old mark or the new one.
const stateDir = Deno.env.get('LAN_SIGNER_STATE_DIR');
const markFile = stateDir ? `${stateDir}/replay-mark` : '';
const store = stateDir ? {
  read: () => {
    try { return Deno.readTextFileSync(markFile); } catch (error) {
      if (error instanceof Deno.errors.NotFound) return null;
      throw error;
    }
  },
  write: (text: string) => {
    const next = `${markFile}.new`;
    const file = Deno.openSync(next, { write: true, create: true, truncate: true, mode: 0o600 });
    try {
      const bytes = new TextEncoder().encode(text);
      let done = 0;
      while (done < bytes.length) done += file.writeSync(bytes.subarray(done));
      file.syncSync();
    } finally {
      file.close();
    }
    Deno.renameSync(next, markFile);
  },
} : undefined;

// The switch of the encrypted messages (WH-701): LAN_SIGNER_SERVER_KEY, the public key in config/lan-encryption/settings.json of the state, which
// scripts/lan.sh writes and removes; scripts/compose.sh passes it on. The private key is in the file beside it, which this service alone reads.
// When anything is missing or does not fit, the service runs as it does without the encryption and says so in its log and its health answer, which
// lan.sh reads before it tells any phone. The log names what is wrong and nothing a file holds.
const encryptionDir = '/etc/warehouse/lan-encryption';
async function encryption(): Promise<SignerDeps['sealed']> {
  const expected = Deno.env.get('LAN_SIGNER_SERVER_KEY');
  if (!expected) return undefined;
  let step = 'private.key cannot be read';
  try {
    const text = Deno.readTextFileSync(`${encryptionDir}/private.key`).trim();
    step = 'private.key does not hold a key';
    if (!/^[0-9a-f]{64}$/.test(text)) throw new Error();
    const key = await importServerKey(fromHex(text));
    step = 'private.key is not the key of the settings';
    if (toHex(key.publicKey) !== expected) throw new Error();
    step = 'settings.json cannot be read';
    // Read at each sign-in too: the facility's name or address may have changed since.
    const settings = () => {
      const { instanceId, origin, name } = JSON.parse(Deno.readTextFileSync(`${encryptionDir}/settings.json`));
      if (typeof origin !== 'string' || typeof name !== 'string' || !UUID.test(instanceId)) throw new Error();
      return { origin, name, instance_id: instanceId };
    };
    return { instanceId: settings().instance_id, code: { key, facility: settings } };
  } catch {
    console.error(`lan-signer: the warehouse network is NOT encrypted: ${step}`);
    return undefined;
  }
}

const handle = createSigner({
  env: name => Deno.env.get(name),
  fetch: (input, init) => fetch(input, init),
  now: () => Date.now(),
  // Monotonic (WH-700): the service's clock is the start time plus this, so a wall clock set back after the start locks no phone out.
  monotonic: () => performance.now(),
  store,
  sealed: await encryption(),
  log: line => console.error(line),
});

Deno.serve(handle);
