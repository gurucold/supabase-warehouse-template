// Every call of a function to a server outside the installation goes through outsideFetch: MSG91, the Claude API, the association's key
// address, and the print bridge where its address is https.
//
// Over https the edge runtime offers HTTP/2, and its HTTP/2 part keeps empty frames without a limit (GHSA-q83h-524g-xf6h, repaired in no
// edge runtime up to v1.83.0): a server we call could fill the memory of the `functions` container, and sign-in, PDFs and printing would
// stop. The client made here offers HTTP/1.1 only and checks certificates like the runtime's own. Over plain http the runtime speaks
// HTTP/1.1 anyway, so an http address keeps the runtime's own client.

// One for each worker, made at its first call; it ends with the worker.
let client: Deno.HttpClient | undefined;

function http1Client(): Deno.HttpClient | undefined {
  try {
    // No idle connections: over HTTP/1.1 a server may close one at the very moment the next request goes out on it, and that sign-in code
    // or print would fail.
    return client ??= Deno.createHttpClient({ http2: false, poolMaxIdlePerHost: 0 });
  } catch (error) {
    // The call is made all the same, with the runtime's own client: a sign-in code must go out, and all that is lost is a shield against a
    // server the facility chose itself.
    console.error('outside-fetch: no HTTP/1.1 client, the runtime\'s own is used:', error instanceof Error ? error.name : 'unknown');
    return undefined;
  }
}

/** `send` (fetch, or a test's stand-in for it) for an address outside the installation: over HTTP/1.1, and a redirect is an error. */
export const outsideFetch = (send: typeof fetch = (input, init) => fetch(input, init)): typeof fetch => (input, init) => {
  const own = /^http:/i.test(String(input)) ? undefined : http1Client();
  return send(input, { ...init, redirect: 'error', ...(own ? { client: own } : {}) });
};
