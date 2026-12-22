// "Are you there" (GET /hello): every phone asks it, and the container's health check did too. Its answer is a fixed text, so the router
// gives it itself and starts no worker for it.
//
// The health check (docker/docker-compose.yml) asks /hello/worker instead: that answer also proves that a worker can start. It starts one
// at most every PROOF_LASTS_MS; in between the last proof counts, and questions at the same moment share one start (anybody may ask this
// address, so a start for each would let a stranger fill the server with workers). A proof that fails is not kept, so the next check tries again, and a
// runtime that cannot start workers is reported unhealthy after its three tries.
export const HELLO_TEXT = '"Hello from Edge Functions!"';
export const WORKER_PROOF_PATH = '/hello/worker';
export const PROOF_LASTS_MS = 5 * 60 * 1000;

export const helloResponse = () => new Response(HELLO_TEXT, { headers: { 'Content-Type': 'application/json' } });

// `start` starts the worker of functions/hello and gives its answer. It gets the request of the one whose question began the start: the
// runtime wants to know for whom a worker is asked. The start does not end when that one hangs up.
export function helloAnswerer({ now, start }: { now: () => number; start: (asker: Request) => Promise<Response> }): (path: string, asker: Request) => Promise<Response> {
  let provedAt: number | null = null;
  let starting: Promise<boolean> | null = null;
  const prove = async (asker: Request) => {
    const answer = await start(asker);
    const proved = answer.status === 200 && await answer.text() === HELLO_TEXT;
    if (proved) provedAt = now();
    return proved;
  };
  return async (path, asker) => {
    if (path !== WORKER_PROOF_PATH) return helloResponse();
    if (provedAt !== null && now() - provedAt < PROOF_LASTS_MS) return helloResponse();
    // All who ask while a worker is starting wait for that one start; when it is over, however it ended, the next question starts anew.
    starting ??= prove(asker).finally(() => { starting = null; });
    return await starting ? helloResponse() : new Response('A worker did not answer', { status: 503 });
  };
}
