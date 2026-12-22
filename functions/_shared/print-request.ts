// Duplicate-print guard for the three preprinted print functions.
//
// The app sends an optional `request_id` (uuid) per user print action and reuses it for that action's retries. With one:
//   1. a print_jobs row for (user, request_id) that already exists is answered, never printed again (duplicate: true);
//   2. otherwise a `queued` row carrying the request_id is inserted BEFORE the bytes are sent (the unique index on
//      (user_id, request_id) makes a concurrent twin fail the insert: it gets the winner's row, and prints nothing);
//   3. after the send the same row is updated to printing / unknown / failed (finishPrintJob).
// Without a request_id (an older app) the `queued` row is written before the send too, only without the id: a repeat cannot be told then.
// On a database that has no print_jobs.request_id yet (migration 151 not applied: one warning is logged per worker), a request with an id
// keeps the old order: send first, then insert the row. A row of a failed send (status failed: nothing reached the printer) is claimed
// again by a retry with the same request_id, so a real failure can be retried.
// WH-754: a print that cannot be recorded is not sent, and a request_id can use only the row of its own kind and range.
//
// Needs only print-transport.ts (and what that imports).

import type { JobOutcome } from './print-transport.ts';
import { printFailureBody, UNCONFIRMED_NOTE } from './print-transport.ts';

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export type RequestIdResult = { ok: true; requestId: string | null } | { ok: false; response: Response };

/** The optional request_id of a body: absent or null = none; anything but a uuid is a 400 (never silently ignored). */
export function readRequestId(value: unknown): RequestIdResult {
  if (value === undefined || value === null) return { ok: true, requestId: null };
  if (typeof value === 'string' && UUID.test(value)) return { ok: true, requestId: value.toLowerCase() };
  return {
    ok: false,
    response: new Response(
      JSON.stringify({ success: false, error: 'request_id must be a uuid', code: 'INVALID_REQUEST_ID', timestamp: new Date().toISOString() }, null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 400 },
    ),
  };
}

export type PrintRangeResult = { ok: true; start: string; end: string } | { ok: false; response: Response };

// The form of a document number: 1 to 40 characters (print_jobs holds 50, a number has at most 20), no
// control or invisible character and no line break, and not only blanks.
const RANGE_END = /^(?=.*\S)[^\p{C}\p{Zl}\p{Zp}]{1,40}$/u;

/** The start and end number of a print, checked before anything is read or logged: a text of the right length and form, or a 400. */
export function readPrintRange(start: unknown, end: unknown): PrintRangeResult {
  if (typeof start === 'string' && typeof end === 'string' && RANGE_END.test(start) && RANGE_END.test(end)) return { ok: true, start, end };
  return {
    ok: false,
    response: new Response(
      JSON.stringify({ success: false, error: 'The start and end number must be a text of 1 to 40 characters', code: 'INVALID_RANGE', timestamp: new Date().toISOString() }, null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 400 },
    ),
  };
}

/** The part of the REST client this module uses (supabase-rest.ts). */
interface Rest {
  from(table: string): any;
}

export interface JobMeta {
  job_type: 'GRN' | 'Dispatch' | 'Invoice';
  document_range_start: string;
  document_range_end: string;
  document_count: number;
  user_id: string;
  user_name: string | null;
  content_size: number;
  printer_name: string;
}

export interface ExistingJob {
  id: string;
  status: string;
  cups_job_id: number | null;
  error_message: string | null;
  document_count: number | null;
}

/** An existing row as it is read: with what it was made for. */
interface StoredJob extends ExistingJob { job_type: string; document_range_start: string; document_range_end: string }

export type StartedJob =
  | { kind: 'duplicate'; row: ExistingJob }
  | { kind: 'row'; id: string }      // a queued row exists; finishPrintJob updates it
  | { kind: 'refused'; response: Response } // nothing may be sent: answer this
  | { kind: 'late' };                // no row yet (no request_id column); finishPrintJob inserts it after the send (old order)

// null = not known yet; false = the column is missing (migration 151 not applied).
let requestIdColumn: boolean | null = null;

/** Test hook: forget what was learnt about the column. */
export function resetRequestIdColumnCache(): void {
  requestIdColumn = null;
}

function isMissingColumn(error: { message?: string; code?: string } | null): boolean {
  if (!error) return false;
  // 42703 undefined_column (a filter or select), PGRST204 (an insert/update body names a column the schema cache lacks).
  return (error.code === '42703' || error.code === 'PGRST204') && /request_id/.test(error.message ?? '');
}

function noteMissingColumn(): void {
  if (requestIdColumn !== false) {
    console.warn('print-request: print_jobs.request_id does not exist (migration 151 is not applied); the duplicate-print guard is off and rows are written after the send');
  }
  requestIdColumn = false;
}

const COLUMNS = 'id,status,cups_job_id,error_message,document_count,job_type,document_range_start,document_range_end';

async function findExisting(supabase: Rest, userId: string, requestId: string): Promise<{ row: StoredJob | null; missing: boolean }> {
  const { data, error } = await supabase
    .from('print_jobs')
    .select(COLUMNS)
    .eq('user_id', userId)
    .eq('request_id', requestId)
    .maybeSingle();
  if (isMissingColumn(error)) { noteMissingColumn(); return { row: null, missing: true }; }
  if (error) throw new Error(`print_jobs lookup failed: ${error.message}`);
  return { row: (data as StoredJob | null) ?? null, missing: false };
}

const firstCharacters = (text: string, count: number): string => Array.from(text).slice(0, count).join('');

/** The row for a print. The columns hold 100 characters: a longer name is cut, so it can never be the reason that a print is not recorded. */
function rowOf(meta: JobMeta): JobMeta {
  return { ...meta, user_name: meta.user_name === null || meta.user_name === undefined ? null : firstCharacters(meta.user_name, 100), printer_name: firstCharacters(meta.printer_name, 100) };
}

/** The print could not be recorded, so nothing is sent: the answer of a print that failed (502 PRINTER_FAILED). */
function notRecorded(error: { code?: string } | null): StartedJob {
  // The code only: the message and the details can hold the row, with the person's name.
  console.error(`print-request: the print_jobs row could not be written, nothing is printed: code=${error?.code || 'none'}`);
  return {
    kind: 'refused',
    response: new Response(
      JSON.stringify(printFailureBody({ kind: 'failed', error: 'The print could not be recorded, so nothing was printed' }, null), null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 502 },
    ),
  };
}

/** The request_id belongs to another print of this person: it is neither answered with that one nor recorded under it. */
function otherDocument(): StartedJob {
  return {
    kind: 'refused',
    response: new Response(
      JSON.stringify({ success: false, error: 'This request_id was used for another print', code: 'REQUEST_ID_REUSED', timestamp: new Date().toISOString() }, null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 409 },
    ),
  };
}

const samePrint = (row: StoredJob, meta: JobMeta): boolean =>
  row.job_type === meta.job_type && row.document_range_start === meta.document_range_start && row.document_range_end === meta.document_range_end;

/**
 * Call after the document is built and before anything is sent. A `duplicate` result means: answer it with
 * duplicateResponse and send nothing. A `refused` result carries its answer: send nothing either.
 * A failure of the lookup itself throws (the caller answers 500, nothing was printed): guessing "no duplicate" there could
 * print twice.
 */
export async function startPrintJob(supabase: Rest, meta: JobMeta, requestId: string | null): Promise<StartedJob> {
  if (requestId === null) {
    // An older app: no repeat can be told, but the print is recorded before it is sent all the same.
    const { data, error } = await supabase.from('print_jobs').insert({ ...rowOf(meta), status: 'queued' }).select('id').single();
    const id = (data as { id?: string } | null)?.id;
    return error || !id ? notRecorded(error) : { kind: 'row', id };
  }
  if (requestIdColumn === false) return { kind: 'late' };

  const existing = await findExisting(supabase, meta.user_id, requestId);
  if (existing.missing) return { kind: 'late' };
  if (existing.row) return samePrint(existing.row, meta) ? await claimIfFailed(supabase, existing.row, meta) : otherDocument();

  const inserted = await supabase
    .from('print_jobs')
    .insert({ ...rowOf(meta), request_id: requestId, status: 'queued' })
    .select(COLUMNS)
    .single();
  if (isMissingColumn(inserted.error)) { noteMissingColumn(); return { kind: 'late' }; }
  if (inserted.error) {
    if (inserted.error.code === '23505') {
      // A concurrent twin won the unique index: it prints, this one does not.
      const twin = await findExisting(supabase, meta.user_id, requestId);
      if (twin.row) return samePrint(twin.row, meta) ? { kind: 'duplicate', row: twin.row } : otherDocument();
    }
    return notRecorded(inserted.error);
  }
  const id = (inserted.data as ExistingJob | null)?.id;
  return id ? { kind: 'row', id } : notRecorded(null);
}

async function claimIfFailed(supabase: Rest, row: ExistingJob, meta: JobMeta): Promise<StartedJob> {
  if (row.status !== 'failed') return { kind: 'duplicate', row };
  // Nothing reached the printer last time: this retry may print. Only one retry wins the status change.
  // created_at is reset too: sweep-print-jobs ages a row by it, and an old failed row re-queued now would otherwise be settled
  // as 'unknown' while this retry is still printing.
  const now = new Date().toISOString();
  const { data, error } = await supabase
    .from('print_jobs')
    .update({ status: 'queued', error_message: null, cups_job_id: null, completed_at: null, document_count: meta.document_count, content_size: meta.content_size, printer_name: rowOf(meta).printer_name, created_at: now, updated_at: now })
    .eq('id', row.id)
    .eq('status', 'failed')
    .select('id');
  if (!error && Array.isArray(data) && data.length === 1) return { kind: 'row', id: row.id };
  if (error) console.error('print-request: could not re-queue the failed print_jobs row:', error.code);
  return { kind: 'duplicate', row: { ...row, status: 'queued' } };
}

/** Records the outcome of the send. Returns the row id (null when there is no row). */
export async function finishPrintJob(supabase: Rest, started: StartedJob, meta: JobMeta, outcome: JobOutcome): Promise<string | null> {
  if (started.kind === 'row') {
    const patch = outcome.kind === 'failed'
      ? { status: 'failed', error_message: outcome.error.slice(0, 500), updated_at: new Date().toISOString() }
      : { ...outcome.row, updated_at: new Date().toISOString() };
    const { error } = await supabase.from('print_jobs').update(patch).eq('id', started.id);
    if (error) console.error('print-request: could not update the print_jobs row:', error.code);
    return started.id;
  }
  if (started.kind === 'late' && outcome.kind !== 'failed') {
    // The old order. request_id is not written: there is no such column.
    const { data, error } = await supabase.from('print_jobs').insert({ ...rowOf(meta), ...outcome.row }).select().single();
    if (error) console.error('print-request: Failed to log print job:', error.code);
    return (data as { id?: string } | null)?.id ?? null;
  }
  return null;
}

/** The answer for a request that was already handled (nothing is printed). `range` is echoed like the normal answer. */
export function duplicateResponse(row: ExistingJob, range: { start: string; end: string }): Response {
  const timestamp = new Date().toISOString();
  // Same answer as the first time for a job the printer never confirmed: it may be on paper. A row still 'queued' is another
  // attempt still sending (or one that died before it recorded anything): nothing says it printed, so it is answered the same
  // way (the app shows its "not confirmed, check the printer" text for PRINT_UNCONFIRMED), never as a success.
  if ((row.status === 'unknown' && row.error_message === UNCONFIRMED_NOTE) || row.status === 'queued') {
    return new Response(
      JSON.stringify({ ...printFailureBody({ kind: 'unconfirmed', row: { cups_job_id: null, status: 'unknown', error_message: UNCONFIRMED_NOTE } }, row.id), duplicate: true }, null, 2),
      { headers: { 'Content-Type': 'application/json' }, status: 502 },
    );
  }
  return new Response(
    JSON.stringify({
      success: true,
      duplicate: true,
      message: 'This print request was already handled; nothing was printed again',
      range: { start: range.start, end: range.end, count: row.document_count },
      print_job: { print_job_id: row.id, cups_job_id: row.cups_job_id, status: row.status },
      timestamp,
    }, null, 2),
    { headers: { 'Content-Type': 'application/json' }, status: 200 },
  );
}
