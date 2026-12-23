import { verifySignedInRequest } from '../_shared/jwt.ts';
import { createAuthErrorResponse } from '../_shared/auth-helpers.ts';
import { securityHeaders } from '../_shared/security-headers.ts';
import { workerEnv } from './worker-env.ts';
import { letterheadReader } from './letterhead-reader.ts';
import { workerLimits } from './worker-limits.ts';
import { helloAnswerer } from './hello.ts';

// ingest-sensor-readings is called by the sensor bridge with its own ingest key, not a user token.
const publicFunctions = new Set(['hello', 'get-public-config', 'operator-otp', 'central-exchange', 'ingest-sensor-readings',
  // WH-146 (local-only facility): the pairing code is redeemed before the phone has any key or session, and the app download page is for anyone on the Wi-Fi.
  // Both answer 404 unless INGRESS=local-only.
  'pairing-redeem', 'app-download']);
const printFunctions = new Set(['get-printer-status', 'print-grn-preprinted', 'print-dispatch-preprinted', 'print-invoice-preprinted']);
// Not behind a user's sign-in: they check for the service-role key themselves (scripts/watch.mjs calls sweep-print-jobs).
const serviceFunctions = new Set(['sweep-print-jobs']);
// cancel-print-job is not in printFunctions: a job already on its way can still be stopped while printing is turned off.
const allowed = new Set([...publicFunctions, ...serviceFunctions, 'get-config', ...printFunctions, 'cancel-print-job',
  'generate-grn-pdf', 'generate-dispatch-pdf', 'generate-invoice-pdf', 'generate-customer-stock-pdf', 'generate-report-pdf',
  'generate-statement-pdf', 'generate-temperature-report-pdf',
  // The accountant pack (WH-158): a zip answered in the body, nothing uploaded.
  'generate-accountant-pack',
  // A photographed page of the GRN register, read by Claude (WH-706). Off unless the capability is on and the server has a key.
  'read-grn-page']);

// The four document PDFs print the optional letterhead image (setup.sh --letterhead-file); the report PDFs do not.
// The temperature report (WH-157) prints it too.
const letterheadFunctions = new Set(['generate-grn-pdf', 'generate-dispatch-pdf', 'generate-invoice-pdf', 'generate-customer-stock-pdf',
  'generate-temperature-report-pdf']);
// The answers that tell a phone whether this server encrypts the warehouse network, and with which key (WH-701).
const encryptionFunctions = new Set(['get-public-config', 'get-config', 'pairing-redeem']);
// Routes that need capabilities.sensors in the instance manifest (a facility without sensors answers SENSORS_OFF).
const sensorFunctions = new Set(['generate-temperature-report-pdf']);
const readLetterhead = letterheadReader({
  env: name => Deno.env.get(name),
  stat: async path => { const info = await Deno.stat(path); return { isFile: info.isFile, size: info.size, mtimeMs: info.mtime?.getTime() ?? 0 }; },
  readFile: path => Deno.readFile(path),
  log: line => console.error(line),
});

// capabilities.sensors of the instance manifest, read like printingEnabled; unreadable counts as off.
async function sensorsEnabled(): Promise<boolean> {
  try {
    const path = Deno.env.get('INSTANCE_MANIFEST_PATH');
    if (!path) return false;
    const manifest = JSON.parse(await Deno.readTextFile(path));
    return manifest?.capabilities?.sensors === true;
  } catch {
    console.error('main: the instance manifest could not be read for the sensors check');
    return false;
  }
}

// capabilities.printing of the instance manifest. A manifest that cannot be read or parsed counts as off (nothing prints on a guess).
async function printingEnabled(): Promise<boolean> {
  try {
    const path = Deno.env.get('INSTANCE_MANIFEST_PATH');
    if (!path) return false;
    const manifest = JSON.parse(await Deno.readTextFile(path));
    return manifest?.capabilities?.printing === true;
  } catch {
    console.error('main: the instance manifest could not be read for the printing check');
    return false;
  }
}

// Reading a register page needs both: capabilities.registerPhoto of the instance manifest and the facility's own Anthropic key. The app
// is told only that both are there (get-public-config), the key itself goes to read-grn-page's worker alone.
async function registerPhotoReady(): Promise<boolean> {
  if (!Deno.env.get('ANTHROPIC_API_KEY')?.trim()) return false;
  try {
    const path = Deno.env.get('INSTANCE_MANIFEST_PATH');
    if (!path) return false;
    const manifest = JSON.parse(await Deno.readTextFile(path));
    return manifest?.capabilities?.registerPhoto === true;
  } catch {
    console.error('main: the instance manifest could not be read for the register photo check');
    return false;
  }
}

// The runtime hands a request to a worker only when it carries the runtime's own mark (the "supabase tag"), which a request made here does
// not have. The worker gets a clean request with the mark of the one that asked, so no header or body of a stranger reaches it. The mark
// names the connection the question came in on and only tells the runtime when it may close the worker's side: when the asker hangs up,
// before or during the start, the worker still answers, so those who wait for the same start get their answer.
const answerHello = helloAnswerer({
  now: () => performance.now(),
  start: async asker => {
    const worker = await startWorker('hello', {});
    const question = new Request('http://localhost/hello');
    EdgeRuntime.applySupabaseTag(asker, question);
    return await worker.fetch(question);
  },
});

// Every worker starts here. The limits written here are those of every function that worker-limits.ts does not name. The computing
// limits are the runtime's own of v1.79.3, written down so that a new version cannot change them unseen: these functions read from the
// database, build one page and wait for others, so 2 seconds of computing stop only one that runs away.
async function startWorker(name: string, extra: Record<string, string>) {
  return await EdgeRuntime.userWorkers.create({
    servicePath: `/home/deno/functions/${name}`,
    memoryLimitMb: 150,
    workerTimeoutMs: 60000,
    cpuTimeSoftLimitMs: 1000,
    cpuTimeHardLimitMs: 2000,
    noModuleCache: false,
    envVars: workerEnv(name, Deno.env.toObject(), extra),
    ...workerLimits[name],
  });
}

Deno.serve(async (req: Request) => {
  const path = new URL(req.url).pathname;
  const name = path.split('/')[1];
  if (!allowed.has(name)) return new Response('Function not found', { status: 404, headers: securityHeaders });
  try {
    if (name === 'hello') return await answerHello(path, req);
    // Each function still checks its caller itself; this keeps the anon key out
    // of any function added later without that check.
    if (!publicFunctions.has(name) && !serviceFunctions.has(name)) await verifySignedInRequest(req);
    // Printing is a capability of the installation (setup: scripts/set-capability.mjs printing on). While it is off the print
    // routes refuse, whatever the printer settings say. The manifest is read the way get-public-config reads it.
    if (printFunctions.has(name) && !(await printingEnabled())) {
      return new Response(JSON.stringify({ success: false, code: 'PRINTING_OFF', error: 'Printing is not set up for this facility' }),
        { status: 503, headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    }
    if (sensorFunctions.has(name) && !(await sensorsEnabled())) {
      return new Response(JSON.stringify({ success: false, code: 'SENSORS_OFF', error: 'Sensors are not set up for this facility' }),
        { status: 503, headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    }
    if (name === 'read-grn-page' && !(await registerPhotoReady())) {
      return new Response(JSON.stringify({ success: false, code: 'REGISTER_PHOTO_OFF', error: 'Reading a register page is not set up for this facility' }),
        { status: 503, headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' } });
    }
    // A worker receives only the variables listed for it in worker-env.ts.
    const extra: Record<string, string> = {};
    if (name === 'get-public-config') {
      const path = Deno.env.get('INSTANCE_MANIFEST_PATH');
      if (!path) throw new Error('Instance manifest path missing');
      extra.INSTANCE_MANIFEST_JSON = await Deno.readTextFile(path);
      extra.REGISTER_PHOTO_READY = String(await registerPhotoReady());
    }
    // release.json and app-compat.json (setup.sh, scripts/release-info.mjs) from the public directory. A file that cannot be read is
    // left out: get-public-config then answers a null release, and 503 without app-compat.json (functions/_shared/release-info.ts).
    if (name === 'get-public-config' || name === 'get-config') {
      const directory = Deno.env.get('PUBLIC_DIR');
      const files: [string, string][] = name === 'get-config' ? [['RELEASE_JSON', 'release.json']] : [['RELEASE_JSON', 'release.json'], ['APP_COMPAT_JSON', 'app-compat.json']];
      for (const [variable, file] of files) {
        try { if (directory) extra[variable] = await Deno.readTextFile(`${directory}/${file}`); } catch { console.error(`${name}: ${file} could not be read`); }
      }
    }
    // network-encryption.json (scripts/lan.sh) is there only while this server encrypts the warehouse network. One that is there and cannot be read
    // is passed on as an empty text, which the functions refuse: without it a phone would take the encryption as turned off.
    if (encryptionFunctions.has(name) && Deno.env.get('LAN_ENABLED') === 'true') {
      try { extra.ENCRYPTION_JSON = await Deno.readTextFile(`${Deno.env.get('PUBLIC_DIR')}/network-encryption.json`); } catch (error) {
        if (!(error instanceof Deno.errors.NotFound)) {
          console.error(`${name}: network-encryption.json could not be read`);
          extra.ENCRYPTION_JSON = '';
        }
      }
    }
    // Central sign-in with keys from a file of the installation instead of a
    // fetch: the worker gets the file's text. A file that cannot be read is
    // left out, and the function then answers "keys unavailable".
    if (name === 'central-exchange') {
      const file = Deno.env.get('CENTRAL_JWKS_FILE');
      const directory = Deno.env.get('CENTRAL_JWKS_DIR');
      if (file && directory && /^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$/.test(file)) {
        try {
          extra.CENTRAL_JWKS_JSON = await Deno.readTextFile(`${directory}/${file}`);
        } catch {
          console.error('central-exchange: the key file could not be read');
        }
      }
    }
    // The optional letterhead image of the four document PDFs, read from the public directory like the key file above
    // and passed as a finished data URI; a missing or unusable image is logged by the reader and left out.
    if (letterheadFunctions.has(name)) {
      const uri = await readLetterhead();
      if (uri) extra.LETTERHEAD_DATA_URI = uri;
    }
    const worker = await startWorker(name, extra);
    return await worker.fetch(req);
  } catch (error) {
    return createAuthErrorResponse(error, securityHeaders, req);
  }
});
