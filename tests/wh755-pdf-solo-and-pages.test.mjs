// WH-755: long report PDFs are rendered alone (X-Render-Solo: true when > 50 estimated pages),
// refused at > 120 estimated pages with HTTP 400, GST invoice page estimates match column widths
// across all 3 tax layouts, report-definitions reuses Intl.Collator, and temperature-report-pdf
// hoists Intl.DateTimeFormat and accepts an optional precomputed rows array.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { register } from 'node:module';
import {
  estimatePages, gstWidths, MAX_PDF_PAGES, REPORT_WIDTHS, SOLO_PDF_PAGES,
} from '../functions/_shared/document-pages.ts';
import { buildReport } from '../functions/_shared/report-definitions.ts';
import { parseReportRequest } from '../functions/_shared/report-request.ts';
import { installDeno, json, profileAnswer, signToken, withFetch } from './print-harness.mjs';

register('./ts-transform-hooks.mjs', import.meta.url);

installDeno({
  JWT_SECRET: 'isolated-print-test-secret-never-used-in-a-deployment',
  SUPABASE_URL: 'http://gateway.test',
  SUPABASE_PUBLIC_URL: 'https://public.warehouse.test',
  SUPABASE_ANON_KEY: 'unit-anon-key',
  SUPABASE_SERVICE_ROLE_KEY: 'unit-service-key',
  PDF_RENDERER_URL: 'http://pdf-renderer.test:3000',
});

const { reportPdf } = await import('../functions/_shared/report-pdf.ts');
const { stretchRows, temperatureReportHtml, timeText, dayText } = await import('../functions/_shared/temperature-report-pdf.ts');
const { money } = await import('../functions/_shared/gst-document-html.ts');

function makeStockRows(count, itemName = 'Potato Bag') {
  return Array.from({ length: count }, (_, i) => ({
    item_id: `00000000-0000-4000-9000-${String(i + 1).padStart(12, '0')}`,
    item_name: `${itemName} ${i + 1}`,
    packaging: '50 kg Bag',
    total_stock: 100 + i,
    total_weight: 5000 + i,
    grn_count: 1,
    customer_count: 1,
  }));
}

async function callReportPdf(items) {
  const token = await signToken('authenticated');
  const rendererCalls = [];
  let response;
  await withFetch(async (call) => {
    const url = String(call.url);
    if (url.startsWith('http://pdf-renderer.test:3000/')) {
      rendererCalls.push({ url, headers: new Headers(call.headers) });
      return new Response(new Uint8Array([0x25, 0x50, 0x44, 0x46, 0x2d]), {
        status: 200,
        headers: { 'Content-Type': 'application/pdf' },
      });
    }
    const path = new URL(url).pathname;
    if (path.endsWith('/user_profiles')) return profileAnswer('admin');
    if (path.endsWith('/rpc/operator_pdf_take')) return json(200, { success: true, data: { id: '00000000-0000-4000-8000-000000000099' } });
    if (path.endsWith('/rpc/operator_pdf_give_back')) return json(200, { success: true });
    if (path.endsWith('/rpc/get_item_wise_stock_list')) {
      return json(200, { success: true, data: { items, total_count: items.length } });
    }
    if (path.endsWith('/system_settings')) {
      return json(200, { value: 'Fictional Cold Storage' });
    }
    if (path.includes('/storage/v1/object/documents/')) {
      return json(200, { Key: 'documents/report/item-stock-summary/all/test.pdf' });
    }
    if (path.includes('/storage/v1/object/sign/documents/')) {
      return json(200, { signedURL: 'http://gateway.test/storage/v1/object/sign/documents/report/test.pdf?token=fake-signed-token' });
    }
    return json(404, { error: `unexpected ${path}` });
  }, async () => {
    response = await reportPdf(new Request('http://edge.test/generate-report-pdf', {
      method: 'POST',
      headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify({ report: 'item-stock-summary' }),
    }));
  });
  return {
    status: response.status,
    headers: response.headers,
    body: await response.json(),
    rendererCalls,
  };
}

test('WH-755: document-pages estimates 1,000-line GST invoices by column count across all 3 layouts', () => {
  assert.equal(MAX_PDF_PAGES, 120);
  assert.equal(SOLO_PDF_PAGES, 50);

  // CGST+SGST (11 cols), IGST (8-9 cols), no-tax (6-7 cols)
  assert.deepEqual(gstWidths(11), { first: 16, other: 12 });
  assert.deepEqual(gstWidths(9), { first: 23, other: 16 });
  assert.deepEqual(gstWidths(8), { first: 23, other: 16 });
  assert.deepEqual(gstWidths(7), { first: 32, other: 21 });
  assert.deepEqual(gstWidths(6), { first: 32, other: 21 });

  const makeGstRows = (cols) => Array.from({ length: 1000 }, (_, i) => {
    const first = `Sample Potato Cold Storage Lot ${i + 1} / GRN-1234 / DISP-5678`;
    const rest = Array.from({ length: cols - 1 }, (__, c) => `1234.5${c}`);
    return [first, ...rest];
  });

  const cgstPages = estimatePages(makeGstRows(11), gstWidths(11));
  const igstPages = estimatePages(makeGstRows(9), gstWidths(9));
  const noTaxPages = estimatePages(makeGstRows(7), gstWidths(7));

  // Measured WH-755 baseline: 1,000 CGST+SGST lines (11 cols) print on 78 pages; estimate >= 78.
  assert.ok(cgstPages >= 78, `expected CGST+SGST 1,000-line estimate >= 78, got ${cgstPages}`);
  assert.ok(igstPages > 0 && noTaxPages > 0, 'all GST layouts must produce positive page counts');
  // Narrower column tables (more columns) produce >= page estimates than wider ones for the same text.
  assert.ok(cgstPages >= igstPages, `expected 11-col (${cgstPages}) >= 9-col (${igstPages})`);
  assert.ok(igstPages >= noTaxPages, `expected 9-col (${igstPages}) >= 7-col (${noTaxPages})`);
  assert.deepEqual(REPORT_WIDTHS, { first: 34, other: 34 });
  assert.equal(money(123456.5), '1,23,456.50');
});

test('WH-755: reportPdf sends X-Render-Solo only above 50 pages and returns security + no-store headers', async () => {
  // Small report (well below 50 pages): no X-Render-Solo header
  const small = await callReportPdf(makeStockRows(100));
  assert.equal(small.status, 200);
  assert.equal(small.body.success, true);
  assert.equal(small.headers.get('Cache-Control'), 'no-store');
  assert.equal(small.headers.get('X-Content-Type-Options'), 'nosniff');
  assert.equal(small.rendererCalls.length, 1);
  assert.equal(small.rendererCalls[0].headers.get('x-render-solo'), null);

  // Large report (~65 pages > SOLO_PDF_PAGES=50, <= MAX_PDF_PAGES=120): X-Render-Solo: true
  const large = await callReportPdf(makeStockRows(2000));
  assert.equal(large.status, 200);
  assert.equal(large.body.success, true);
  assert.equal(large.headers.get('Cache-Control'), 'no-store');
  assert.equal(large.headers.get('X-Content-Type-Options'), 'nosniff');
  assert.equal(large.rendererCalls.length, 1);
  assert.equal(large.rendererCalls[0].headers.get('x-render-solo'), 'true');
});

test('WH-755: reportPdf refuses reports estimated above 120 pages with HTTP 400 without calling renderer', async () => {
  // 2,500 rows with 100-char item names wrap heavily under REPORT_WIDTHS (34), exceeding 120 pages.
  const huge = await callReportPdf(makeStockRows(2500, 'X'.repeat(100)));
  assert.equal(huge.status, 400);
  assert.equal(huge.body.success, false);
  assert.match(huge.body.error, /Document is too long to print \(about \d+ pages; the limit is 120\)/);
  assert.equal(huge.headers.get('X-Content-Type-Options'), 'nosniff');
  assert.equal(huge.rendererCalls.length, 0, 'must not call pdf-renderer when over MAX_PDF_PAGES');
});

test('WH-755: report-definitions reuses a hoisted Intl.Collator for sorting text rows including Gujarati', () => {
  const source = readFileSync(new URL('../functions/_shared/report-definitions.ts', import.meta.url), 'utf8');
  assert.match(source, /const byText = new Intl\.Collator\('en', \{ numeric: true, sensitivity: 'base' \}\);/);
  assert.match(source, /return byText\.compare\(String\(left\), String\(right\)\);/);
  assert.doesNotMatch(source, /localeCompare\(/, 'compare() must reuse Intl.Collator instead of calling localeCompare');

  const req = parseReportRequest({ report: 'item-stock-summary', sort: { field: 'item', order: 'asc' }, lang: 'gu' });
  const built = buildReport(req, {
    items: [
      { item_id: '2', item_name: 'Item 10', packaging: 'Bag', total_stock: 10 },
      { item_id: '1', item_name: 'Item 2', packaging: 'Bag', total_stock: 20 },
      { item_id: '3', item_name: 'બટાકા', packaging: 'Bag', total_stock: 30 },
      { item_id: '4', item_name: 'આલુ', packaging: 'Bag', total_stock: 40 },
    ],
  });
  const names = built.rows.map(r => r[0]);
  // Numeric-aware ordering: Item 2 before Item 10; Gujarati order preserved via Collator.
  assert.ok(names.indexOf('Item 2') < names.indexOf('Item 10'));
  assert.equal(names.length, 4);
  assert.ok(names.includes('બટાકા') && names.includes('આલુ'));
});

test('WH-755: temperature-report-pdf hoists Intl.DateTimeFormat and accepts optional precomputed rows', () => {
  const source = readFileSync(new URL('../functions/_shared/temperature-report-pdf.ts', import.meta.url), 'utf8');
  assert.match(source, /const indiaClock = new Intl\.DateTimeFormat\(/);
  assert.match(source, /const indianNumber = new Intl\.NumberFormat\('en-IN'\);/);

  assert.equal(timeText('2026-11-11T08:35:00Z'), '11-11-2026 14:05');
  assert.equal(dayText('2026-11-11T08:35:00Z'), '11-11-2026');

  const report = {
    made_at: '2026-11-12T06:00:00Z',
    made_by: 'Fictional Operator',
    record_started_at: '2026-01-01T00:00:00Z',
    silent_minutes: 30,
    device: { id: '00000000-0000-4000-8000-000000000001', name: 'Chamber 1', location: 'Floor A', active: true },
    period: { from_date: '2026-11-11', to_date: '2026-11-12', from: '2026-11-11T00:00:00Z', to: '2026-11-12T00:00:00Z', timezone: 'Asia/Kolkata' },
    hourly_part: null,
    limits: { at_start: { min: 2, max: 6 }, changes: [], not_recorded_before: null },
    summary: {
      temperature: { min: 2.5, max: 7.2, avg: 4.1 },
      humidity: { min: 80, max: 88, avg: 84 },
      readings: 288, too_warm_s: 1800, too_cold_s: 0, no_readings_s: 0, covered_share: 1,
    },
    chart: { bucket_s: 300, points: [], limit_steps: [{ from: '2026-11-11T00:00:00Z', min: 2, max: 6 }] },
    stretches: [{
      kind: 'too_warm',
      started_at: '2026-11-11T08:00:00Z',
      ended_at: '2026-11-11T08:30:00Z',
      worst: 7.2, limit: 6, beyond: 1.2, source: 'raw',
      alert: { posted_at: '2026-11-11T08:05:00Z', reason: null },
    }],
    changes: [],
    changes_not_recorded_before: null,
  };

  const defaultHtml = temperatureReportHtml(report, 'Fictional Cold Storage');
  const computedRows = stretchRows(report);
  const customRows = [['Custom Kind', 'Custom Start', 'Custom End', '30 min', '7.2 °C', 'Custom Alert']];
  const withComputedHtml = temperatureReportHtml(report, 'Fictional Cold Storage', undefined, computedRows);
  const withCustomHtml = temperatureReportHtml(report, 'Fictional Cold Storage', undefined, customRows);

  assert.equal(withComputedHtml, defaultHtml, 'passing stretchRows(report) must match default output');
  assert.match(withCustomHtml, /<td>Custom Kind<\/td><td>Custom Start<\/td>/, 'optional rows parameter must be rendered directly');
});
