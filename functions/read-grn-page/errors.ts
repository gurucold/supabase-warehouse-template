import {
  APIConnectionError, APIError, APIUserAbortError,
} from '../vendor/anthropic.mjs';

// Every way a reading can fail, by the code the app maps to its own text (tech contract of WH-706). The English text is for operators.
// Nothing Anthropic answers is passed on or logged, apart from the fixed words that name the kind of an error.

const FAILURES = {
  REGISTER_PHOTO_OFF: [503, 'Reading a register page is not set up for this facility'],
  NOT_ALLOWED: [403, 'This account may not create a GRN'],
  PHOTO_REFUSED: [400, 'The photo must be one JPEG of at most 6 MB and 8000 pixels a side'],
  LIMIT_PERSON: [429, 'The limit of register pages a day is reached for this person'],
  LIMIT_FACILITY: [503, 'The credit or the spend limit of the facility\'s Anthropic account is used up'],
  SERVER_NO_INTERNET: [503, 'The server could not reach the Claude API'],
  TOOK_TOO_LONG: [504, 'The reading was not finished in time'],
  UNREADABLE: [422, 'The page cannot be read from this photo'],
  NOT_A_PAGE: [422, 'The photo does not show a page of the GRN register'],
  SEVERAL_GRNS: [422, 'The photo shows more than one GRN'],
  READ_FAILED: [502, 'The page could not be read'],
} as const satisfies Record<string, readonly [number, string]>;
export type FailureCode = keyof typeof FAILURES;

export class ReadFailure extends Error {
  readonly code: FailureCode;
  readonly status: number;
  /** For the log: a kind of error, never a text of it. */
  readonly kind: string;
  constructor(code: FailureCode, kind = '', status?: number) {
    super(FAILURES[code][1]);
    this.code = code;
    this.status = status ?? FAILURES[code][0];
    this.kind = kind;
  }
}

const SPEND_CODES = new Set(['enforced_spend_limit_reached', 'contract_spend_limit_reached', 'linked_organization_spend_limit_reached']);
const PHOTO_CODES = new Set(['image_dimensions_too_large', 'media_processing_failed']);
// Used-up credit and a spend limit set in the Console have neither a type nor a code of their own: the API answers 400
// invalid_request_error and says it in the text only (platform.claude.com/docs/en/api/rate-limits, "Setting your own spend limit").
export const SPEND_TEXTS = ['credit balance is too low', 'You have reached your specified API usage limits',
  'You have reached your specified workspace API usage limits'];

const word = (value: unknown): string => (typeof value === 'string' && /^[a-z_]{1,60}$/.test(value) ? value : '');

/** An error thrown by the call to the Claude API as one of the failures above. */
export function apiFailure(error: unknown): ReadFailure {
  if (error instanceof APIUserAbortError) return new ReadFailure('TOOK_TOO_LONG');
  if (error instanceof APIConnectionError) return new ReadFailure('SERVER_NO_INTERNET');
  if (!(error instanceof APIError)) return new ReadFailure('READ_FAILED', 'answer_cut_short');
  const status = typeof error.status === 'number' ? error.status : 0;
  const type = word(error.type), code = word(error.errorCode);
  const kind = [status || 'stream', type, code].filter(part => part !== '').join(' ');
  const saysSpent = status === 400 && type === 'invalid_request_error' && code === '' && SPEND_TEXTS.some(text => String(error.message).includes(text));
  if (type === 'billing_error' || SPEND_CODES.has(code) || saysSpent) return new ReadFailure('LIMIT_FACILITY', kind);
  if (status === 413) return new ReadFailure('PHOTO_REFUSED', kind, 413);
  if (PHOTO_CODES.has(code)) return new ReadFailure('PHOTO_REFUSED', kind);
  return new ReadFailure('READ_FAILED', kind);
}
