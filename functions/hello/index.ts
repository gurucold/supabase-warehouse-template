import { helloResponse } from '../main/hello.ts';

// The worker behind the health check only (functions/main/hello.ts); phones are answered by the router.
Deno.serve(() => helloResponse());
