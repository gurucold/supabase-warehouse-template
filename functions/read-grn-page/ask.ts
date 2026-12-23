import { outsideFetch } from '../_shared/outside-fetch.ts';
import { Anthropic } from '../vendor/anthropic.mjs';
import { apiFailure, ReadFailure } from './errors.ts';
import { ANSWER_SCHEMA, EFFORT, MAX_TOKENS, MODEL, PROMPT } from './prompt.ts';

// The one call to the Claude API. The address is fixed here, so no setting can send a photo or the key elsewhere, and outsideFetch refuses
// a redirect, so no answer can either.
const API = 'https://api.anthropic.com';

function base64(bytes: Uint8Array): string {
  let binary = '';
  for (let at = 0; at < bytes.length; at += 32768) binary += String.fromCharCode(...bytes.subarray(at, at + 32768));
  return btoa(binary);
}

/** One reading, never tried twice: the text of the answer, or a ReadFailure. */
export async function ask(photo: Uint8Array, apiKey: string, signal: AbortSignal): Promise<string> {
  let message;
  try {
    // logLevel off: the client would otherwise write requests or errors to the log when its environment asks for it.
    const client = new Anthropic({ apiKey, baseURL: API, fetch: outsideFetch(), maxRetries: 0, logLevel: 'off', openTelemetry: false });
    message = await client.messages.stream({
      model: MODEL,
      max_tokens: MAX_TOKENS,
      output_config: { effort: EFFORT, format: { type: 'json_schema', schema: ANSWER_SCHEMA } },
      messages: [{ role: 'user', content: [
        { type: 'image', source: { type: 'base64', media_type: 'image/jpeg', data: base64(photo) } },
        { type: 'text', text: PROMPT },
      ] }],
    }, { signal }).finalMessage();
  } catch (error) {
    throw signal.aborted ? new ReadFailure('TOOK_TOO_LONG') : apiFailure(error);
  }
  // Anything but a finished answer (refused, cut short at the limit, not in the asked shape) is a failed reading.
  if (message.stop_reason !== 'end_turn') throw new ReadFailure('READ_FAILED', `stop_reason ${/^[a-z_]{1,40}$/.test(message.stop_reason) ? message.stop_reason : 'other'}`);
  return message.content.flatMap((block: { type: string; text?: string }) => (block.type === 'text' ? [block.text] : [])).join('');
}
