// WH-732: a print range of more than 100 live documents prints nothing, records no print_jobs row,
// and answers 422 TOO_MANY_DOCUMENTS (max: 100). Exactly 100 live documents (including 100 live + cancelled)
// proceed to print, and a client-supplied limit_count is ignored.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import {
  baseEnvironment, fakeCups, fakePrintJobs, json, loadFunction, profileAnswer, signToken, withFetch,
} from './print-harness.mjs';
import { MAX_PRINT_DOCUMENTS, PRINT_READ_LIMIT, tooManyDocuments } from '../functions/_shared/print-limit.ts';

const makeGrn = (n) => ({
  id: `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`,
  grn_no: String(n),
  grn_date: '2026-04-01',
  customer_name: 'Fictional Cold Party',
  vehicle_no: 'GJ01AA0001',
  total_quantity: 10,
  total_weight: 500,
  items: [{ item_name: 'Sample Potato', quantity: 10, weight: 500, mark: 'M1', rack_no: 'R1' }],
});

const makeDispatch = (n) => ({
  id: `00000000-0000-4000-8100-${String(n).padStart(12, '0')}`,
  disp_no: String(n),
  disp_date: '2026-04-02',
  customer_name: 'Fictional Cold Party',
  vehicle_no: 'GJ01AA0002',
  total_quantity: 5,
  total_weight: 250,
  items: [{ item_name: 'Sample Potato', quantity: 5, weight: 250, grn_no: String(n), mark: 'M1', rack_no: 'R1' }],
});

const makeInvoice = (n) => ({
  id: `00000000-0000-4000-8200-${String(n).padStart(12, '0')}`,
  inv_no: String(n),
  invoice_label: String(n),
  inv_fin_year: 2026,
  inv_date: '2026-04-03',
  customer_name: 'Fictional Cold Party',
  grn_no: String(n),
  subtotal: 100,
  labour: 10,
  tax_amount: 0,
  discount: 0,
  total: 110,
  items: [{ item_name: 'Sample Potato', quantity: 10, weight: 500, rate: 10, storage_amount: 100, amount: 100, grn_no: String(n) }],
});

const HANDLERS = [
  {
    name: 'print-grn-preprinted',
    rpc: 'get_grn_range_for_print',
    label: 'GRNs',
    body: (extra = {}) => ({ start_gr_no: '1', end_gr_no: '120', ...extra }),
    make: makeGrn,
  },
  {
    name: 'print-dispatch-preprinted',
    rpc: 'get_dispatch_range_for_print',
    label: 'dispatches',
    body: (extra = {}) => ({ start_disp_no: '1', end_disp_no: '120', ...extra }),
    make: makeDispatch,
  },
  {
    name: 'print-invoice-preprinted',
    rpc: 'get_invoice_range_for_print',
    label: 'invoices',
    body: (extra = {}) => ({ start_inv_no_str: '1', end_inv_no_str: '120', inv_fin_year: 2026, ...extra }),
    make: makeInvoice,
  },
];

async function startFakeBridge() {
  const seen = [];
  const server = http.createServer((req, res) => {
    const chunks = [];
    req.on('data', chunk => chunks.push(chunk));
    req.on('end', () => {
      seen.push({ method: req.method, url: req.url, bytes: Buffer.concat(chunks).length });
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ success: true }));
    });
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    seen,
    close: () => new Promise(resolve => server.close(resolve)),
  };
}

async function invokeHandler({ handlerName, rpcName, body, rpcReply, transport = 'cups' }) {
  const bridge = transport === 'bridge' ? await startFakeBridge() : null;
  const env = baseEnvironment(
    transport === 'bridge'
      ? { PRINT_TRANSPORT: 'bridge', PRINTER_NAME: 'LQ1310_RAW', PRINTBRIDGE_URL: bridge.url, PRINTBRIDGE_TOKEN: 'fictional-test-bridge-token-0123456789' }
      : { PRINT_TRANSPORT: 'cups', PRINTER_NAME: 'LQ1310_RAW' },
  );
  const handler = await loadFunction(handlerName, env);
  const token = await signToken('authenticated');
  const cups = await fakeCups(() => ({ statusCode: 'successful-ok', 'job-attributes-tag': { 'job-id': 42, 'job-state': 'completed' } }));
  const jobs = fakePrintJobs();
  const rpcBodies = [];
  let response;
  const prevEdgeRuntime = globalThis.EdgeRuntime;
  globalThis.EdgeRuntime = { waitUntil: () => {} };
  if (bridge) globalThis.Deno.connect = async () => ({ close() {} });
  try {
    await withFetch(async (call) => {
      const urlStr = typeof call.url === 'string' ? call.url : String(call.url);
      if (urlStr.startsWith('http://127.0.0.1:')) {
        bridge.seen.push({ method: call.method, url: urlStr });
        return json(200, { success: true });
      }
      const path = new URL(urlStr).pathname;
      if (path.endsWith('/user_profiles')) return profileAnswer('admin');
      if (path.endsWith(`/rpc/${rpcName}`)) {
        rpcBodies.push(JSON.parse(String(call.body ?? '{}')));
        return json(200, rpcReply);
      }
      if (path.endsWith('/print_jobs')) return jobs.route(call);
      return json(404, { error: `unexpected ${path}` });
    }, async () => {
      response = await handler(new Request(`http://edge.test/${handlerName}`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
        body: JSON.stringify(body),
      }));
    });
    return {
      status: response.status,
      json: await response.json(),
      rpcBodies,
      cupsRequests: cups.requests.length,
      bridgeRequests: bridge ? bridge.seen.length : 0,
      jobRows: jobs.rows.length,
      jobRequests: jobs.requests.length,
    };
  } finally {
    globalThis.EdgeRuntime = prevEdgeRuntime;
    await cups.close();
    if (bridge) await bridge.close();
  }
}

test('WH-732: print-limit exports MAX_PRINT_DOCUMENTS=100, PRINT_READ_LIMIT=101, and boundary check', async () => {
  assert.equal(MAX_PRINT_DOCUMENTS, 100);
  assert.equal(PRINT_READ_LIMIT, 101);
  assert.equal(tooManyDocuments(0, 'invoices'), null);
  assert.equal(tooManyDocuments(100, 'invoices'), null);

  for (const kind of ['invoices', 'GRNs', 'dispatches']) {
    const res = tooManyDocuments(101, kind);
    assert.ok(res instanceof Response, `expected Response for 101 ${kind}`);
    assert.equal(res.status, 422);
    const body = await res.json();
    assert.equal(body.success, false);
    assert.equal(body.code, 'TOO_MANY_DOCUMENTS');
    assert.equal(body.max, 100);
    assert.equal(body.error, `Nothing was printed. At most 100 ${kind} can be printed at a time. Choose a smaller range.`);
    assert.equal(typeof body.timestamp, 'string');
  }
});

for (const spec of HANDLERS) {
  test(`WH-732: ${spec.name} refuses 101 live ${spec.label} with 422 without printing or recording a job`, async () => {
    const docs = Array.from({ length: 101 }, (_, i) => spec.make(i + 1));
    const result = await invokeHandler({
      handlerName: spec.name,
      rpcName: spec.rpc,
      body: spec.body({ limit_count: 500 }),
      rpcReply: { success: true, data: docs, message: null },
    });

    assert.equal(result.status, 422);
    assert.equal(result.json.success, false);
    assert.equal(result.json.code, 'TOO_MANY_DOCUMENTS');
    assert.equal(result.json.max, 100);
    assert.match(result.json.error, new RegExp(`^Nothing was printed\\. At most 100 ${spec.label} can be printed at a time\\.`));
    assert.equal(result.cupsRequests, 0, 'must not contact CUPS');
    assert.equal(result.jobRows, 0, 'must not insert print_jobs row');
    assert.equal(result.jobRequests, 0, 'must not touch print_jobs table');
    assert.equal(result.rpcBodies.length, 1);
    assert.equal(result.rpcBodies[0].limit_count, 101, 'client limit_count must be ignored in favor of PRINT_READ_LIMIT');
  });

  test(`WH-732: ${spec.name} allows exactly 100 live ${spec.label} and prints once`, async () => {
    const docs = Array.from({ length: 100 }, (_, i) => spec.make(i + 1));
    const rpcReply = spec.label === 'invoices'
      ? {
          success: true,
          data: docs,
          skipped: [{ inv_no: '999', invoice_label: '999', inv_fin_year: 2026, invoice_id: '00000000-0000-4000-8300-000000000999', reason: 'cancelled' }],
          message: null,
        }
      : { success: true, data: docs, message: null };
    const result = await invokeHandler({
      handlerName: spec.name,
      rpcName: spec.rpc,
      body: spec.body(),
      rpcReply,
      transport: 'bridge',
    });

    assert.equal(result.status, 200);
    assert.equal(result.json.success, true);
    assert.equal(result.rpcBodies[0].limit_count, 101);
    assert.equal(result.bridgeRequests, 1, 'expected single print job submission for 100 live documents');
    assert.equal(result.jobRows, 1, 'expected print_jobs row recorded for accepted print');
  });
}
