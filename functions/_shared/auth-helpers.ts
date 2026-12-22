import { verifyRequest } from './jwt.ts';
import { restBaseUrl } from './rest-url.ts';

export interface UserProfile {
  id: string;
  auth_user_id: string;
  name: string;
  display_name: string;
  mobile: string;
  role: 'admin' | 'supervisor' | 'staff' | 'customer' | 'user';
  active: boolean;
}
export interface AuthError { status: number; message: string; code?: string }

export async function validateUserAccess(req: Request): Promise<UserProfile> {
  const payload = await verifyRequest(req);
  // Only a signed-in user's token passes. The service key is for calls between
  // containers; it names no profile and has no session that could be revoked.
  if (payload.role !== 'authenticated' || typeof payload.sub !== 'string' ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(payload.sub)) {
    throw { status: 401, message: 'User access token required' };
  }
  const url = Deno.env.get('SUPABASE_URL');
  const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (!url || !key) throw { status: 500, message: 'Server configuration missing' };
  let response: Response;
  try {
    response = await fetch(`${restBaseUrl(url, Deno.env.get('SUPABASE_REST_URL'))}/user_profiles?auth_user_id=eq.${encodeURIComponent(payload.sub)}&select=id,auth_user_id,name,display_name,mobile,role,active`, {
      // Preserve the caller JWT so PostgREST's session hook checks revocation too.
      headers: { apikey: key, Authorization: req.headers.get('Authorization')! },
      signal: AbortSignal.timeout(15000),
      redirect: 'error',
    });
  } catch {
    // PostgREST stopped or unreachable (no gateway answers 502 for it any more): the same 503 as a bad answer.
    throw { status: 503, message: 'Profile lookup unavailable' };
  }
  if (response.status === 401 || response.status === 403) throw { status: 403, message: 'Session expired or revoked' };
  if (!response.ok) throw { status: 503, message: 'Profile lookup unavailable' };
  const profiles = await response.json();
  if (!Array.isArray(profiles) || profiles.length !== 1 || !profiles[0].active) {
    throw { status: 403, message: 'Profile missing or inactive' };
  }
  return profiles[0];
}

// The optional second argument preserves compatibility with existing callers.
export async function validatePrintAccess(req: Request, _supabase?: unknown): Promise<UserProfile> {
  const profile = await validateUserAccess(req);
  // Admin, supervisor and staff print (owner decision of 2026-11-07); customers and other roles do not. The code lets the app tell this 403 apart.
  if (!['admin', 'supervisor', 'staff'].includes(profile.role)) {
    throw { status: 403, code: 'PRINT_FORBIDDEN', message: 'Admin, supervisor or staff access required to print' };
  }
  return profile;
}

// The id the gateway gave this request (docker/nginx/api-locations.conf, X-Request-Id; random, no user data). Only a value of exactly
// 32 lowercase hex characters is repeated into a log line: anything else (a request that did not come through the gateway, or one
// whose header was altered) is '-', so a log line can never carry text chosen by a client.
export function requestId(req?: Request): string {
  const value = req?.headers.get('x-request-id') ?? '';
  return /^[0-9a-f]{32}$/.test(value) ? value : '-';
}

// The class of the error (TypeError, TimeoutError, ...), never its message: a message can quote a URL or a value. Plain thrown objects have none.
export function errorName(error: unknown): string {
  const name = typeof error === 'object' && error !== null && 'name' in error ? String(error.name) : '';
  return /^[A-Za-z][A-Za-z0-9_]{0,39}$/.test(name) ? name : 'unknown';
}

// `req` is optional so existing callers keep working; pass it so the log line of a server-side failure carries the request id.
export function createAuthErrorResponse(error: unknown, extraHeaders: Record<string, string> = {}, req?: Request): Response {
  const status = typeof error === 'object' && error !== null && 'status' in error ? Number(error.status) : 500;
  const safeStatus = [400, 401, 403, 404, 405, 409, 429, 503].includes(status) ? status : 500;
  // A failure of ours (500 or 503) is the one a client cannot explain: log the status and the id, the class of the error and never its message, a token or a header.
  if (safeStatus >= 500) console.error(`auth error status=${safeStatus} error=${errorName(error)} request_id=${requestId(req)}`);
  const message = safeStatus < 500 && typeof error === 'object' && error !== null && 'message' in error ? String(error.message) : 'Server unavailable';
  // A machine-readable code, only for a refusal that names one (an upper-case word list such as PRINT_FORBIDDEN).
  const code = safeStatus < 500 && typeof error === 'object' && error !== null && 'code' in error && /^[A-Z][A-Z_]{1,39}$/.test(String(error.code)) ? String(error.code) : undefined;
  return new Response(JSON.stringify({ success: false, error: message, ...(code ? { code } : {}) }), {
    status: safeStatus, headers: { ...extraHeaders, 'Content-Type': 'application/json', 'Cache-Control': 'no-store' },
  });
}
