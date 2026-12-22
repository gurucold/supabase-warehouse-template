import { validateUserAccess } from '../_shared/auth-helpers.ts';
import { ask } from './ask.ts';
import { handle, TIME_LIMIT_MS } from './handler.ts';

// The request handling lives in handler.ts so it can be tested without the runtime.
Deno.serve((req: Request) => handle(req, {
  env: name => Deno.env.get(name),
  fetch: (input, init) => fetch(input, init),
  log: line => console.error(line),
  now: () => new Date(),
  timeLimitMs: TIME_LIMIT_MS,
  signedIn: validateUserAccess,
  ask,
}));
