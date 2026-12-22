// The limits of the workers that need others than the router's own (functions/main/index.ts: 150 MB, 60 seconds, 1 and 2 seconds of
// computing). A worker is stopped at its limit whatever it is doing, so none of these is open-ended.
//
// How the runtime counts (edge-runtime v1.79.3, policy per_worker): the time and the computing time belong to the worker, not to one
// request. A worker takes new requests until half its life or its soft computing limit, whichever comes first, and is ended at the full
// life or the hard limit with whatever is still running. So a request is sure of half the life and of hard minus soft of computing.
export type WorkerLimits = {
  memoryLimitMb?: number;
  workerTimeoutMs?: number;
  cpuTimeSoftLimitMs?: number;
  cpuTimeHardLimitMs?: number;
};

export const workerLimits: Readonly<Record<string, WorkerLimits>> = {
  // The app package goes through the worker at the phone's speed: 61 MB at 1 Mbit/s take 8 minutes, and at a facility without internet
  // there is no other way to get the app. Half of the 30 minutes is the time the LAN signer allows the same download
  // (docker/lan-signer/signer.ts, STREAM_TIMEOUT_MS). The computing is only copying, but it adds up over every phone of that quarter of
  // an hour.
  'app-download': { workerTimeoutMs: 30 * 60 * 1000, cpuTimeSoftLimitMs: 10000, cpuTimeHardLimitMs: 20000 },
  // Up to 50,000 rows become files and one zip in the worker: about 1 second on a fast computer, several on a slow one. The memory is for
  // the rows themselves, one pack at a time (functions/_shared/accountant-pack.ts, MAX_READ_BYTES): the largest pack that is not refused as
  // too large needs more than 150 MB, and a worker stopped for its memory could not say so.
  'generate-accountant-pack': { memoryLimitMb: 300, cpuTimeSoftLimitMs: 10000, cpuTimeHardLimitMs: 20000 },
  // A print is followed for up to 52 seconds (functions/_shared/print-monitor-rule.ts), and prints of one kind that follow each other
  // share a worker: with 60 seconds of life the second one could have only 31, and its record then stayed "printing" until the 5-minute
  // checker called it unknown. With 120 each print is sure of 60. A worker of its own for each print would do it too, but one login could
  // then fill the container's memory with workers.
  'print-grn-preprinted': { workerTimeoutMs: 120000 },
  'print-dispatch-preprinted': { workerTimeoutMs: 120000 },
  'print-invoice-preprinted': { workerTimeoutMs: 120000 },
  // A page is read for up to 55 seconds (read-grn-page, TIME_LIMIT_MS), so that worker lives more than twice as long; and names are
  // compared with the whole customer and item lists, which for a few pages in a row needs more computing time than the others.
  'read-grn-page': { workerTimeoutMs: 120000, cpuTimeSoftLimitMs: 10000, cpuTimeHardLimitMs: 20000 },
};
