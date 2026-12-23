import { createAuthErrorResponse, requestId } from '../_shared/auth-helpers.ts';
import { restBaseUrl } from '../_shared/rest-url.ts';
import { securityHeaders } from '../_shared/security-headers.ts';
import { ReadFailure } from './errors.ts';
import { BadPhoto, cleanJpeg } from './jpeg.ts';
import { buildReading, type Facts, grnNumber, type Lists } from './checks.ts';
import type { Entry } from './names.ts';
import { type Page, parseAnswer } from './prompt.ts';

// POST /functions/v1/read-grn-page (WH-706): one photographed page of the paper GRN register, read by Claude, answered as the values of
// a new GRN with marks where the person should look. Nothing is saved but the day's count of readings.
//
// Order: the key, the caller, the caller's limit, the photo, the count, the reading, the server's own checks, the names. A refused caller
// and a refused photo are not counted and cost nothing.
// The photo goes to Anthropic and nowhere else. The facility's lists are read after the answer has come and never leave the server.
// Never logged: the photo, anything read from it, a name, the key, Anthropic's text. A failure logs its code and kind.

export const PHOTO_MAX_BYTES = 6 * 1024 * 1024;
/** From the start of the request: the gateway waits 60 seconds for an answer. The router gives this worker its longer life. */
export const TIME_LIMIT_MS = 55000;
const RPC_TIME_LIMIT_MS = 15000;

/** Everything the handler reaches outside itself, so tests can stand in for it. */
export type HandlerDeps = {
  env: (name: string) => string | undefined;
  fetch: typeof fetch;
  log: (line: string) => void;
  now: () => Date;
  timeLimitMs: number;
  /** Refuses a caller that is not a signed-in, active user (throws { status, message }). */
  signedIn: (req: Request) => Promise<unknown>;
  /** The reader's answer as text; throws a ReadFailure. */
  ask: (photo: Uint8Array, apiKey: string, signal: AbortSignal) => Promise<string>;
};

const answer = (body: unknown, status: number): Response => new Response(JSON.stringify(body), {
  status, headers: { ...securityHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
});

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null && !Array.isArray(value);

// The body, stopped at the limit whatever Content-Length says.
async function readPhoto(req: Request, signal: AbortSignal): Promise<Uint8Array> {
  if ((req.headers.get('Content-Type') ?? '').split(';')[0].trim().toLowerCase() !== 'image/jpeg') throw new ReadFailure('PHOTO_REFUSED', 'content_type');
  if (Number(req.headers.get('Content-Length')) > PHOTO_MAX_BYTES) throw new ReadFailure('PHOTO_REFUSED', 'size', 413);
  const reader = req.body?.getReader();
  if (!reader) throw new ReadFailure('PHOTO_REFUSED', 'empty');
  const stop = () => void reader.cancel().catch(() => {});
  signal.addEventListener('abort', stop, { once: true });
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    while (true) {
      const { value, done } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > PHOTO_MAX_BYTES) throw new ReadFailure('PHOTO_REFUSED', 'size', 413);
      chunks.push(value);
    }
  } finally {
    signal.removeEventListener('abort', stop);
    stop();
  }
  if (signal.aborted) throw new ReadFailure('TOOK_TOO_LONG');
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  return bytes;
}

type Rpc = (name: string, args?: Record<string, unknown>) => Promise<unknown>;

// The database functions, called with the caller's own token: what the caller may not do or see, this function may not either.
function callerRpc(req: Request, deps: HandlerDeps, signal: AbortSignal): Rpc {
  const url = deps.env('SUPABASE_URL'), key = deps.env('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !key) throw new ReadFailure('READ_FAILED', 'configuration');
  const base = restBaseUrl(url, deps.env('SUPABASE_REST_URL'));
  return async (name, args = {}) => {
    let response: Response;
    let body: unknown;
    try {
      response = await deps.fetch(`${base}/rpc/${name}`, {
        method: 'POST',
        headers: { apikey: key, Authorization: req.headers.get('Authorization') ?? '', 'Content-Type': 'application/json' },
        body: JSON.stringify(args), redirect: 'error', signal: AbortSignal.any([signal, AbortSignal.timeout(RPC_TIME_LIMIT_MS)]),
      });
      body = await response.json();
    } catch {
      throw new ReadFailure(signal.aborted ? 'TOOK_TOO_LONG' : 'READ_FAILED', `${name} unavailable`);
    }
    if (response.ok) return body;
    if (isObject(body) && body.code === '42501') throw new ReadFailure('NOT_ALLOWED');
    throw new ReadFailure('READ_FAILED', `${name} ${response.status}`);
  };
}

// The `data` of a function that answers {success, data}.
async function dataOf(call: Promise<unknown>, name: string): Promise<unknown> {
  const body = await call;
  if (!isObject(body) || body.success !== true) throw new ReadFailure('READ_FAILED', `${name} refused`);
  return body.data;
}

const text = (value: unknown): string | null => (typeof value === 'string' && value.trim() !== '' ? value : null);
function entries(rows: unknown, name: string, extra: (row: Record<string, unknown>) => Partial<Entry>): Entry[] {
  if (!Array.isArray(rows)) throw new ReadFailure('READ_FAILED', `${name} malformed`);
  return rows.flatMap(row => {
    const id = isObject(row) ? text(row.id) : null, label = isObject(row) ? text(row.name) : null;
    return id && label ? [{ id, name: label, ...extra(row) }] : [];
  });
}

// One of the two lists of labels; a facility may have emptied it.
function labels(list: unknown): string[] {
  if (!Array.isArray(list)) throw new ReadFailure('READ_FAILED', 'get_rack_presets malformed');
  return list.flatMap(label => text(label) ?? []);
}

// The lists are short (a warehouse's customers, items and staff, its floors and chambers), so they are read whole, once each: every name of
// the page is then compared with the same rows. A deactivated or deleted customer cannot get a new GRN and is left out.
async function facilityLists(rpc: Rpc): Promise<Lists> {
  const [customers, items, supervisors, presets] = await Promise.all([
    dataOf(rpc('search_customers', { p_search_query: '', p_limit: 100000, p_include_inactive: true }), 'search_customers'),
    rpc('search_items_autocomplete', { p_search_query: '', p_active_only: true }),
    dataOf(rpc('get_supervisors', { search_query: '' }), 'get_supervisors'),
    rpc('get_rack_presets'),
  ]);
  const { floor, chamber } = isObject(presets) ? presets : {};
  const active = Array.isArray(customers) ? customers.filter(row => isObject(row) && row.active === true && row.deleted !== true) : customers;
  return {
    customers: entries(active, 'search_customers', () => ({})),
    items: entries(isObject(items) ? items.items : null, 'search_items_autocomplete', row => ({ packing: text(row.packaging), weighed: row.track_weight !== false })),
    supervisors: entries(supervisors, 'get_supervisors', row => ({ also: text(row.display_name) })),
    places: { floor: labels(floor), chamber: labels(chamber) },
  };
}

// What the database says about the number read: `fill` is the facility's own number for it, where its paper prints an extra letter (WH-809). A
// database from before that rule answers without `fill`, as one without such a letter does: the number is then filled in as read.
function numberFacts(data: unknown): Omit<Facts, 'today'> {
  if (!isObject(data)) return { numberUsed: false };
  const { fill } = data;
  if (!isObject(fill) || typeof fill.number !== 'string') return { numberUsed: data.number_used === true };
  return { numberUsed: fill.number_used === true, fill: { number: fill.number, mark: fill.mark === true } };
}

function readablePage(reply: string): Page {
  const page = parseAnswer(reply);
  if (!page) throw new ReadFailure('READ_FAILED', 'answer_malformed');
  if (!page.page.is_register_page) throw new ReadFailure('NOT_A_PAGE');
  if (page.page.unreadable) throw new ReadFailure('UNREADABLE');
  if (page.page.grn_count_on_page > 1) throw new ReadFailure('SEVERAL_GRNS');
  return page;
}

// The facility's day, as warehouse_security.business_date.
const today = (now: Date): string => new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Kolkata', year: 'numeric', month: '2-digit', day: '2-digit' }).format(now);

async function readPage(req: Request, deps: HandlerDeps, signal: AbortSignal): Promise<Response> {
  const apiKey = deps.env('ANTHROPIC_API_KEY')?.trim();
  if (!apiKey) throw new ReadFailure('REGISTER_PHOTO_OFF');
  await deps.signedIn(req);
  const rpc = callerRpc(req, deps, signal);
  const limit = await dataOf(rpc('register_photo_check'), 'register_photo_check');
  if (isObject(limit) && limit.reached === true) throw new ReadFailure('LIMIT_PERSON');

  let photo: Uint8Array;
  try {
    photo = cleanJpeg(await readPhoto(req, signal));
  } catch (error) {
    throw error instanceof BadPhoto ? new ReadFailure('PHOTO_REFUSED', error.message) : error;
  }
  const count = await dataOf(rpc('register_photo_take'), 'register_photo_take');
  if (!isObject(count) || typeof count.taken !== 'boolean') throw new ReadFailure('READ_FAILED', 'register_photo_take malformed');
  if (!count.taken) throw new ReadFailure('LIMIT_PERSON');

  const page = readablePage(await deps.ask(photo, apiKey, signal));
  const number = grnNumber(page).value;
  const [lists, checked] = await Promise.all([
    facilityLists(rpc),
    number === null ? null : dataOf(rpc('register_photo_check', { p_gr_no: number }), 'register_photo_check'),
  ]);
  const reading = buildReading(page, lists, { today: today(deps.now()), ...numberFacts(checked) });
  return answer({ success: true, reading }, 200);
}

export async function handle(req: Request, deps: HandlerDeps): Promise<Response> {
  if (req.method !== 'POST') return answer({ success: false, error: 'Method not allowed' }, 405);
  try {
    return await readPage(req, deps, AbortSignal.timeout(deps.timeLimitMs));
  } catch (error) {
    // A refused sign-in is a plain { status, message }: answered as every function answers it.
    if (!(error instanceof Error)) return createAuthErrorResponse(error, securityHeaders, req);
    const failure = error instanceof ReadFailure ? error : new ReadFailure('READ_FAILED', 'internal');
    deps.log(`read-grn-page code=${failure.code}${failure.kind ? ` kind="${failure.kind}"` : ''} request_id=${requestId(req)}`);
    return answer({ success: false, code: failure.code, error: failure.message }, failure.status);
  }
}
