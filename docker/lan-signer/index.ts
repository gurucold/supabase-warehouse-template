// The Deno entry of the LAN signer (WH-133), run by the edge runtime of the `functions` image as its main service
// (docker-compose.yml, service lan-signer: `start --main-service /home/deno/lan-signer`). Everything else is in signer.ts.
import { createSigner } from './signer.ts';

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

const handle = createSigner({
  env: name => Deno.env.get(name),
  fetch: (input, init) => fetch(input, init),
  now: () => Date.now(),
  // Monotonic (WH-700): the service's clock is the start time plus this, so a wall clock set back after the start locks no phone out.
  monotonic: () => performance.now(),
  store,
  log: line => console.error(line),
});

Deno.serve(handle);
