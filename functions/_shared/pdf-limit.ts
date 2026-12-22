// How many PDFs one login may make (WH-752). Every function that answers a PDF is served through countedPdf: the caller is checked, the
// PDF is counted before any work starts, and it is taken off the count again when none came of the request. The accountant pack is not
// counted, and paper printing makes no PDF.
import { restClient } from './supabase-rest.ts';
import { validateUserAccess, createAuthErrorResponse } from './auth-helpers.ts';
import type { UserProfile } from './auth-helpers.ts';
import { securityHeaders } from './security-headers.ts';

/** PDFs of one login in the last 60 minutes. The two numbers stand here and nowhere else: the database is told the one that applies. */
export const PDFS_AN_HOUR = { warehouse: 300, everybodyElse: 60 };

// Who gets the higher number. Any other role, one this server does not know included, gets the lower.
const WAREHOUSE_ROLES = ['admin', 'supervisor', 'staff'];

type Handler = (req: Request) => Promise<Response>;

/** Counts one PDF for the login and gives back what takes it off the count again. Throws the refusal when the limit is reached. */
async function takePdf(profile: UserProfile): Promise<() => Promise<void>> {
  // The server key: a login that could call the two functions itself could clear its own count.
  const counter = restClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { timeoutMs: 15000 });
  const limit = WAREHOUSE_ROLES.includes(profile.role) ? PDFS_AN_HOUR.warehouse : PDFS_AN_HOUR.everybodyElse;
  const taken = await counter.rpc('operator_pdf_take', { p_user_id: profile.auth_user_id, p_limit: limit });
  if (taken.error || taken.data?.success !== true) throw { status: 503, message: 'PDF count unavailable' };
  const id = taken.data.data?.id;
  if (!id) throw { status: 429, code: 'PDF_LIMIT_REACHED', message: 'Too many PDFs were made in the last hour. Try again later.' };
  // Best effort: a PDF that stays on the count by mistake leaves it after an hour.
  return async () => { await counter.rpc('operator_pdf_give_back', { p_id: id }); };
}

/** The handler of a PDF function: POST by an active login, within its limit. `make` answers its own failures as a response. */
export const countedPdf = (make: Handler): Handler => async (req) => {
  let giveBack: () => Promise<void>;
  try {
    if (req.method !== 'POST') throw { status: 405, message: 'POST required' };
    giveBack = await takePdf(await validateUserAccess(req));
  } catch (error) { return createAuthErrorResponse(error, securityHeaders, req); }
  let made = false;
  try {
    const response = await make(req);
    made = response.ok;
    return response;
  } finally { if (!made) await giveBack(); }
};
