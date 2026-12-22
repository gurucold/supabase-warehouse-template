// At most this many documents in one print (WH-732). The preprinted print functions ask the database for one more: a range that holds more
// than may print is refused as a whole before anything is built, recorded or sent, so nobody believes that the rest came out too.
// The number is fixed here; nothing in a request can change it.
// This module imports nothing so that the node checks can load it directly.

export const MAX_PRINT_DOCUMENTS = 100;

/** The limit for the range functions: one more than may print tells "exactly 100" from "more". */
export const PRINT_READ_LIMIT = MAX_PRINT_DOCUMENTS + 1;

/** The refusal of a range that holds too many documents (422, told by its code like ALL_SKIPPED), or null when it may print. */
export function tooManyDocuments(count: number, documents: 'invoices' | 'GRNs' | 'dispatches'): Response | null {
  if (count <= MAX_PRINT_DOCUMENTS) return null;
  return new Response(
    JSON.stringify({
      success: false,
      code: 'TOO_MANY_DOCUMENTS',
      error: `Nothing was printed. At most ${MAX_PRINT_DOCUMENTS} ${documents} can be printed at a time. Choose a smaller range.`,
      max: MAX_PRINT_DOCUMENTS,
      timestamp: new Date().toISOString(),
    }, null, 2),
    { headers: { 'Content-Type': 'application/json' }, status: 422 },
  );
}
