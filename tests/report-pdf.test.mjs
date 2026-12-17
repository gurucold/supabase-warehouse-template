import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { createHash } from 'node:crypto';
import { parseReportRequest, reportNames, periodReports, dayNumber, maxSearchLength } from '../functions/_shared/report-request.ts';
import { buildReport, reportDefinitions, reportFilters, reportLevel, reportRefusal, sortFields, unwrapReportBody, formatCell, indiaDay, maxReportRows,
  stockLineBucket }
  from '../functions/_shared/report-definitions.ts';
import { label, labelKeys, missingGujarati } from '../functions/_shared/report-labels.ts';
import { reportHtml, documentHtml } from '../functions/_shared/document-html.ts';
import { workerEnv, workerEnvNames } from '../functions/main/worker-env.ts';

const customer = '11111111-1111-4111-8111-111111111111';
const request = (fields = {}) => parseReportRequest({ report: 'stock-summary', ...fields });
const rejects = (body, message) => assert.throws(() => parseReportRequest(body), error => {
  assert.equal(error.status, 400, JSON.stringify(body));
  assert.equal(error.message, message, JSON.stringify(body));
  return true;
});

test('a report request is accepted with its defaults and with every optional field', () => {
  assert.deepEqual(request(), { report: 'stock-summary', customerId: null, from: null, to: null, sort: null, lang: 'en', status: null, invoicing: null, bucket: null, search: null });
  assert.deepEqual(parseReportRequest({ report: 'grn-activity', customer_id: customer.toUpperCase(), from: '2026-01-01', to: '2026-03-31',
    sort: { field: 'quantity', order: 'asc' }, lang: 'gu' }), {
    report: 'grn-activity', customerId: customer, from: '2026-01-01', to: '2026-03-31', sort: { field: 'quantity', order: 'asc' }, lang: 'gu', status: null,
    invoicing: null, bucket: null, search: null,
  });
  // null is the same as leaving a field out
  assert.deepEqual(request({ customer_id: null, sort: null, lang: null }), request());
  // 450 days, both ends included, is the longest period; one day is the shortest
  assert.equal(parseReportRequest({ report: 'invoice-history', from: '2025-01-01', to: '2026-03-26' }).to, '2026-03-26');
  assert.equal(parseReportRequest({ report: 'customer-activity', from: '2026-02-28', to: '2026-02-28' }).from, '2026-02-28');
  assert.deepEqual([...reportNames].sort(), ['customer-activity', 'dispatch-activity', 'grn-activity', 'invoice-history', 'item-stock-summary', 'stock-aging', 'stock-summary']);
  assert.deepEqual([...periodReports].sort(), ['customer-activity', 'dispatch-activity', 'grn-activity', 'invoice-history']);
});

test('every malformed report request is refused with 400 before anything is read', () => {
  for (const body of [null, undefined, 'stock-summary', 7, [], [{ report: 'stock-summary' }]]) rejects(body, 'Invalid report request');
  rejects({ report: 'stock-summary', extra: 1 }, 'Unknown field in report request');
  rejects({ report: 'stock-summary', customerId: customer }, 'Unknown field in report request');
  for (const report of [undefined, '', 'operations-dashboard', 'Stock-Summary', 'stock_summary', 3, ['stock-summary'], '__proto__']) {
    rejects({ report }, 'Unknown report');
  }
  for (const id of ['', 'not-a-uuid', `${customer}x`, 42, {}, ['x'], '11111111111141118111111111111111']) {
    rejects({ report: 'stock-summary', customer_id: id }, 'customer_id must be a UUID');
  }
  rejects({ report: 'grn-activity' }, 'from and to are required for this report');
  rejects({ report: 'grn-activity', from: '2026-01-01' }, 'from and to are required for this report');
  rejects({ report: 'dispatch-activity', to: '2026-01-01' }, 'from and to are required for this report');
  for (const [from, to] of [['2026-1-01', '2026-01-02'], ['2026-02-30', '2026-03-01'], ['2026-01-01', '2026-13-01'], ['01-01-2026', '2026-01-02'],
    ['2026-01-01T00:00:00Z', '2026-01-02'], [20260101, '2026-01-02'], [null, '2026-01-02'], ['1999-12-31', '2000-01-02'], ['2026-01-01', '']]) {
    rejects({ report: 'invoice-history', from, to }, 'from and to must be dates written YYYY-MM-DD');
  }
  rejects({ report: 'customer-activity', from: '2026-03-02', to: '2026-03-01' }, 'from must not be after to');
  rejects({ report: 'grn-activity', from: '2025-01-01', to: '2026-03-27' }, 'The period must not be longer than 450 days');
  for (const report of ['stock-summary', 'stock-aging', 'item-stock-summary']) {
    rejects({ report, from: '2026-01-01', to: '2026-01-02' }, 'This report has no period; leave out from and to');
    rejects({ report, to: '2026-01-02' }, 'This report has no period; leave out from and to');
  }
  for (const sort of ['date', 3, ['date', 'asc'], true]) rejects({ report: 'stock-summary', sort }, 'sort must be an object');
  rejects({ report: 'stock-summary', sort: { field: 'stock', order: 'asc', nulls: 'last' } }, 'Unknown field in sort');
  for (const field of [undefined, '', 'Stock', 'stock desc', 'a'.repeat(41), 'stock;drop', 5]) {
    rejects({ report: 'stock-summary', sort: { field, order: 'asc' } }, 'sort.field must be a short lower-case name');
  }
  for (const order of [undefined, 'ASC', 'ascending', 1, null]) {
    rejects({ report: 'stock-summary', sort: { field: 'stock', order } }, "sort.order must be 'asc' or 'desc'");
  }
  for (const lang of ['', 'hi', 'EN', 'gu-IN', 1]) rejects({ report: 'stock-summary', lang }, "lang must be 'en' or 'gu'");
  assert.equal(dayNumber('2024-02-29') - dayNumber('2024-02-28'), 1);
  assert.equal(dayNumber('2023-02-29'), null);
});

test('each report reads its existing RPC with the arguments the app uses, at the one-customer and all-customers level', () => {
  const calls = Object.fromEntries(reportNames.map(report => {
    const period = periodReports.has(report) ? { from: '2026-01-01', to: '2026-01-31' } : {};
    const one = parseReportRequest({ report, customer_id: customer, ...period });
    const all = parseReportRequest({ report, ...period });
    return [report, [reportLevel(one).rpc(one), reportLevel(all).rpc(all)]];
  }));
  const dates = { p_from_date: '2026-01-01', p_to_date: '2026-01-31' };
  const items = { p_search_query: null, p_limit: maxReportRows + 1, p_offset: 0, p_sort_by: 'item_name', p_sort_order: 'asc' };
  assert.deepEqual(calls, {
    'grn-activity': [{ name: 'get_customer_grn_activity', args: { p_customer_uuid: customer, ...dates } }, { name: 'get_all_grn_activity', args: dates }],
    'dispatch-activity': [{ name: 'get_customer_dispatch_activity', args: { p_customer_uuid: customer, ...dates } }, { name: 'get_all_dispatch_activity', args: dates }],
    'invoice-history': [{ name: 'get_customer_invoice_summary', args: { p_customer_uuid: customer, ...dates } },
      { name: 'get_customer_invoice_summary', args: { p_customer_uuid: null, ...dates } }],
    'stock-summary': [{ name: 'get_customer_stock_summary', args: { p_customer_uuid: customer } }, { name: 'get_all_stock_summary', args: {} }],
    'stock-aging': [{ name: 'get_stock_aging_report', args: { p_customer_uuid: customer } }, { name: 'get_stock_aging_report', args: { p_customer_uuid: null } }],
    'item-stock-summary': [{ name: 'get_item_wise_stock_list', args: { p_customer_id: customer, ...items } },
      { name: 'get_item_wise_stock_list', args: { p_customer_id: null, ...items } }],
    'customer-activity': [{ name: 'get_customer_activity_detail', args: { p_customer_uuid: customer, ...dates } },
      { name: 'get_all_customer_activity_summary', args: dates }],
  });
  // The item list is sorted by the server (migration 52) for the fields it knows, so a cut list keeps the rows that come first.
  const sorted = parseReportRequest({ report: 'item-stock-summary', sort: { field: 'stock', order: 'desc' } });
  assert.deepEqual(reportLevel(sorted).rpc(sorted).args, { p_customer_id: null, ...items, p_sort_by: 'total_stock', p_sort_order: 'desc' });
  const packaging = parseReportRequest({ report: 'item-stock-summary', sort: { field: 'packaging', order: 'desc' } });
  assert.deepEqual(reportLevel(packaging).rpc(packaging).args, { p_customer_id: null, ...items });
  for (const field of ['constructor', '__proto__', 'hasownproperty']) {
    const odd = parseReportRequest({ report: 'item-stock-summary', sort: { field, order: 'desc' } });
    assert.deepEqual(reportLevel(odd).rpc(odd).args, { p_customer_id: null, ...items }, field);
    assert.deepEqual(buildReport(odd, { items: [] }).sort.field, 'item', field);
  }
  // Every RPC named here is on the list tests/rpc_callers_exist.sql checks against the live schema, after every migration.
  const callers = readFileSync(new URL('../tests/rpc_callers_exist.sql', import.meta.url), 'utf8');
  for (const [one, all] of Object.values(calls)) {
    for (const call of [one, all]) assert.ok(callers.includes(`'${call.name}'`), `${call.name} is not in tests/rpc_callers_exist.sql`);
  }
});

// by_bucket of a stock aging answer (default buckets 120, 240, 364): the PDF prints the item count of the '364+' bucket.
const agingBuckets = {
  '0-120': { item_count: 2, total_quantity: 90, percentage: 100 }, '121-240': { item_count: 0, total_quantity: 0, percentage: 0 },
  '241-364': { item_count: 0, total_quantity: 0, percentage: 0 }, '364+': { item_count: 0, total_quantity: 0, percentage: 0 },
};

// RPC answers in the shapes the functions return (migration 0 bodies, as the app's services read them).
const fixtures = {
  'grn-activity': {
    customer: { success: true, data: { summary: { total_grns: 2, total_quantity: 150, total_invoiced_grns: 1 }, grns: [
      { gr_no: 'Z0002', grn_date: '2026-01-20', total_items: 1, total_qty: 50, total_weight: 30, invoice_status: { invoice_number: null },
        dispatch_summary: { current_stock: 50 }, items: [{ quantity: 50, weight: 30 }] },
      { gr_no: 'Z0010', grn_date: '2026-01-05', total_items: 2, total_qty: 100, total_weight: 75, invoice_status: { invoice_number: '2026-7' },
        dispatch_summary: { current_stock: 40 }, items: [{ quantity: 60, weight: 50 }, { quantity: 40, weight: 25.5 }] },
    ] } },
    all: { success: true, summary: { total_grns: 3, total_customers: 2, total_quantity: 900, total_weight: 1234.5 }, by_customer: [
      { customer_name: 'Amar Traders', grn_count: 1, total_qty: 100, total_weight: 1000, latest_grn: '2026-01-10' },
      { customer_name: 'Bharat Foods', grn_count: 2, total_qty: 800, total_weight: 234.5, latest_grn: '2026-01-15' },
    ] },
  },
  'dispatch-activity': {
    customer: { summary: { total_dispatches: 1, total_quantity: 12, total_weight: 600 }, dispatches: [
      { disp_no: 'I0001', disp_date: '2026-01-12', total_qty: 12, items: [{ source_grn: 'Z0002' }, { source_grn: 'Z0002' }, { source_grn: 'Z0010' }] },
    ] },
    all: { success: true, summary: { total_dispatches: 1, total_customers: 1, total_quantity: 12 }, by_customer: [
      { customer_name: 'Amar Traders', dispatch_count: 1, total_qty: 12, latest_dispatch: '2026-01-12' },
    ] },
  },
  'invoice-history': {
    // The invoice's total (1000) already holds its tax (180); since migration 61 net_total and net_amount are that total.
    customer: { success: true, data: { summary: { total_invoices: 1, net_amount: 1000, paid_amount: 0, pending_amount: 1000 }, invoices: [
      { invoice_number: '2026-7', invoice_date: '2026-01-31', grn_ref: 'Z0010', total: 1000, tax_amount: 180, net_total: 1000, payment_status: { status: 'pending' } },
    ] } },
    all: { success: true, data: { summary: { total_invoices: 1, total_customers: 1, total_amount: 1000, net_amount: 1000 }, by_customer: [
      { customer_name: 'Amar Traders', invoice_count: 1, total_amount: 1000, net_amount: 1000, latest_invoice_date: '2026-01-31' },
    ] } },
  },
  'stock-summary': {
    customer: { summary: { total_items: 1, total_quantity: 90, total_weight_kg: 4500, grn_count: 2 }, items: [
      { item_name: 'Cumin', grns: [
        { gr_no: 'Z0002', date: '2026-01-20', package_mark: 'AT', rack: 'R1', stock: 50, item_weight: 50 },
        { gr_no: 'Z0010', date: '2026-01-05', package_mark: 'AT', rack: 'R2', stock: 40, item_weight: 50 },
      ] },
    ] },
    all: { success: true, summary: { total_customers_with_stock: 1, total_items: 1, total_quantity: 90, total_weight_kg: 4500 }, customers: [
      { customer_name: 'Amar Traders', item_count: 1, grn_count: 2, total_stock: 90, total_weight: 4500 },
    ] },
  },
  'stock-aging': {
    customer: { success: true, data: { summary: { total_quantity: 90, average_age_days: 15, qty_over_365_days: 0 }, by_bucket: agingBuckets, items: [
      { item_name: 'Cumin', gr_no: 'Z0010', grn_date: '2026-01-05', rack: 'R2', current_stock: 40, aging_days: 26, dispatch_info: { last_dispatch_date: '2026-01-12' } },
      { item_name: 'Cumin', gr_no: 'Z0002', grn_date: '2026-01-20', rack: 'R1', current_stock: 50, aging_days: 11, dispatch_info: { last_dispatch_date: null } },
    ] } },
    all: { success: true, data: { summary: { total_customers: 1, total_quantity: 90, average_age_days: 15, qty_over_365_days: 0 }, by_bucket: agingBuckets, by_customer: [
      { customer_name: 'Amar Traders', total_stock: 90, average_age_days: 15, items_over_365_days: 0 },
    ] } },
  },
  'item-stock-summary': {
    customer: { success: true, data: { total_count: 2, items: [
      { item_name: 'Cumin', packaging: 'Bag', grn_count: 2, total_qty: 150, total_stock: 90 },
      { item_name: 'Fennel', packaging: 'Bag', grn_count: 1, total_qty: 20, total_stock: 5 },
    ] } },
    all: { success: true, data: { total_count: 2, summary: { total_stock: 95, total_qty: 170, item_count: 2 }, items: [
      { item_name: 'Cumin', packaging: 'Bag', grn_count: 2, total_qty: 150, total_stock: 90 },
      { item_name: 'Fennel', packaging: 'Bag', grn_count: 1, total_qty: 20, total_stock: 5 },
    ] } },
  },
  'customer-activity': {
    customer: { success: true, data: { summary: { current_stock: 90, total_grns: 2, total_dispatches: 1, total_invoice_amount: 1180,
      total_paid_amount: 0, total_pending_amount: 1180 }, monthly_trends: [
      { month: '2025-12', grn_count: 0, grn_quantity: 0, dispatch_count: 0, dispatch_quantity: 0, invoice_amount: 0, stock_level_end: 0 },
      { month: '2026-01', grn_count: 2, grn_quantity: 150, dispatch_count: 1, dispatch_quantity: 12, invoice_amount: 1180, stock_level_end: 90 },
    ] } },
    all: { success: true, data: { summary: { total_customers: 1, total_current_stock: 90, total_grns: 2, total_dispatches: 1, total_invoice_amount: 1180 }, customers: [
      { customer_name: 'Amar Traders', customer_city: 'Unjha', current_stock: 90, total_grns: 2, total_dispatches: 1, total_invoice_amount: 1180, last_activity_date: '2026-01-31' },
    ] } },
  },
};

const build = (report, level, lang, extra = {}) => {
  const period = periodReports.has(report) ? { from: '2026-01-01', to: '2026-01-31' } : {};
  const req = parseReportRequest({ report, lang, ...period, ...(level === 'customer' ? { customer_id: customer } : {}), ...extra });
  return buildReport(req, unwrapReportBody(fixtures[report][level]));
};

// The columns of each PDF, in English and Gujarati. Labels without Gujarati in the app print the English.
const expectedColumns = {
  'grn-activity': {
    customer: [['GRN number', 'Date', 'Items', 'Quantity', 'Stock', 'Invoice number'],
      ['આવક નં.', 'તારીખ', 'આઇટમ', 'નંગ', 'સ્ટોક', 'ઇન્વૉઇસ નંબર']],
    all: [['Customer', 'GRNs', 'Quantity', 'Latest GRN'], ['વેપારી', 'આવક પાવતી', 'નંગ', 'છેલ્લી આવક પાવતી']],
  },
  'dispatch-activity': {
    customer: [['Dispatch number', 'Date', 'GRN', 'Items', 'Quantity'], ['જાવક નંબર', 'તારીખ', 'આવક પાવતી', 'આઇટમ', 'નંગ']],
    all: [['Customer', 'Dispatches', 'Units dispatched', 'Last dispatch'], ['વેપારી', 'જાવક', 'જાવકના નંગ', 'છેલ્લી જાવક']],
  },
  'invoice-history': {
    customer: [['Invoice number', 'Date', 'GRN', 'Amount', 'Tax', 'Status'],
      ['ઇન્વૉઇસ નંબર', 'તારીખ', 'આવક પાવતી', 'રકમ', 'ટેક્સ', 'સ્થિતિ']],
    all: [['Customer', 'Invoices', 'Amount', 'Latest invoice'], ['વેપારી', 'ઇન્વૉઇસ', 'રકમ', 'છેલ્લું ઇન્વૉઇસ']],
  },
  'stock-summary': {
    customer: [['Item', 'GRN number', 'Date', 'Package mark', 'Rack', 'Stock'],
      ['આઇટમ', 'આવક નં.', 'તારીખ', 'માર્કો', 'રેક', 'સ્ટોક']],
    all: [['Customer', 'Items', 'GRNs', 'Stock'], ['વેપારી', 'આઇટમ', 'આવક પાવતી', 'સ્ટોક']],
  },
  'stock-aging': {
    customer: [['Item', 'GRN number', 'Date', 'Rack', 'Stock', 'Stock age (days)', 'Last dispatch'],
      ['આઇટમ', 'આવક નં.', 'તારીખ', 'રેક', 'સ્ટોક', 'કેટલા દિવસથી (દિવસ)', 'છેલ્લી જાવક']],
    all: [['Customer', 'Stock', 'Average age (days)', 'Over 1 year'], ['વેપારી', 'સ્ટોક', 'સરેરાશ કેટલા દિવસથી (દિવસ)', '૧ વર્ષથી વધુ']],
  },
  'item-stock-summary': {
    customer: [['Item', 'Packaging', 'GRNs', 'Received quantity', 'Stock'], ['આઇટમ', 'પેકિંગ', 'આવક પાવતી', 'આવકના નંગ', 'સ્ટોક']],
    all: [['Item', 'Packaging', 'GRNs', 'Received quantity', 'Stock'], ['આઇટમ', 'પેકિંગ', 'આવક પાવતી', 'આવકના નંગ', 'સ્ટોક']],
  },
  'customer-activity': {
    customer: [['Month', 'GRNs', 'Received quantity', 'Dispatches', 'Units dispatched', 'Amount', 'Stock at month end'],
      ['મહિનો', 'આવક પાવતી', 'આવકના નંગ', 'જાવક', 'જાવકના નંગ', 'રકમ', 'મહિનાના અંતે સ્ટોક']],
    all: [['Customer', 'City', 'Stock', 'GRNs', 'Dispatches', 'Amount', 'Last activity'], ['વેપારી', 'શહેર', 'સ્ટોક', 'આવક પાવતી', 'જાવક', 'રકમ', 'છેલ્લી કામગીરી']],
  },
};

test('each report prints at most seven chosen columns, labelled in English and Gujarati', () => {
  for (const report of reportNames) {
    for (const level of ['customer', 'all']) {
      const [en, gu] = expectedColumns[report][level];
      const english = build(report, level, 'en');
      const gujarati = build(report, level, 'gu');
      assert.deepEqual(english.columns.map(column => column.label), en, `${report} ${level} en`);
      assert.deepEqual(gujarati.columns.map(column => column.label), gu, `${report} ${level} gu`);
      assert.ok(en.length <= 7, `${report} ${level} has too many columns`);
      assert.equal(english.rows[0].length, en.length);
    }
  }
  assert.equal(build('grn-activity', 'customer', 'en').title, 'GRN activity');
  assert.equal(build('stock-aging', 'all', 'gu').title, 'માલ કેટલા દિવસથી પડ્યો છે');
  assert.deepEqual(reportNames.map(report => build(report, 'all', 'gu').title),
    ['આવકની કામગીરી', 'જાવકની કામગીરી', 'ઇન્વૉઇસનો ઇતિહાસ', 'સ્ટોકનો સારાંશ', 'માલ કેટલા દિવસથી પડ્યો છે', 'આઇટમ મુજબ સ્ટોકનો સારાંશ', 'વેપારીની કામગીરી']);
});

test('the Gujarati table holds only the app\'s wording, and the labels it lacks are listed', () => {
  // Every label has Gujarati now: the two that had none ('Latest invoice', 'Last activity') are made of the app's words.
  assert.deepEqual([...missingGujarati], []);
  const gujaratiScript = /[઀-૿]/;
  for (const key of labelKeys) {
    const english = label('en', key);
    const gujarati = label('gu', key);
    if (missingGujarati.includes(english)) assert.equal(gujarati, english, `${key} falls back to English`);
    else if (key !== 'dateRange' && key !== 'updated' && key !== 'showing') assert.match(gujarati, gujaratiScript, `${key} has Gujarati`);
    assert.doesNotMatch(english, gujaratiScript, `${key} English`);
  }
  assert.equal(label('gu', 'dateRange', { from: '01-01-2026', to: '31-01-2026' }), '01-01-2026થી 31-01-2026 સુધી');
  assert.equal(label('en', 'showing', { shown: '2,000', total: '2,500' }), 'Showing 2,000 of 2,500');
  assert.equal(label('gu', 'showing', { shown: '2,000', total: '2,500' }), '2,500માંથી 2,000 દેખાય છે');
  assert.equal(label('en', 'updated', { time: 'now' }), 'Last updated now');
  // Gujarati copied from the app is spot-checked against the app's English for the same key.
  assert.equal(label('gu', 'customer'), 'વેપારી');
  assert.equal(label('gu', 'quantity'), 'નંગ');
  assert.equal(label('gu', 'allCustomers'), 'બધા વેપારી');
  // Filled from other app files: filters.sheet.sortOrder (the reviewed wording of the sort line; the sort sheet's own
  // command, filters.sheet.sortBy, is 'આ મુજબ સૉર્ટ કરો'), components.table.sortedAscending / sortedDescending,
  // invoice.label.tax, users.fields.status, customers.fields.city.
  assert.deepEqual(['sortBy', 'ascending', 'descending', 'tax', 'status', 'city'].map(key => label('gu', key)),
    ['સૉર્ટનો ક્રમ', 'ચઢતા ક્રમમાં', 'ઉતરતા ક્રમમાં', 'ટેક્સ', 'સ્થિતિ', 'શહેર']);
  // The four labels of the wording review of 2026-10-12 (the owner applied its suggestions): the sort line, the cut note, the
  // GRN number column (filters.sort.grnNumberChip) and the stock age column (reports.sort.age). The stock aging REPORT
  // keeps the whole clause as its title, which is its own label, and the long forms stay where the app has them.
  assert.deepEqual(['sortBy', 'grnNumber', 'stockAge', 'titleStockAging'].map(key => label('gu', key)),
    ['સૉર્ટનો ક્રમ', 'આવક નં.', 'કેટલા દિવસથી', 'માલ કેટલા દિવસથી પડ્યો છે']);
  assert.deepEqual(['sortBy', 'showing', 'grnNumber', 'stockAge'].map(key => label('en', key, { shown: '1', total: '2' })),
    ['Sort by', 'Showing 1 of 2', 'GRN number', 'Stock age']);
  assert.equal(label('gu', 'overOneYear'), '૧ વર્ષથી વધુ', 'the fifth doubtful label is left as it was');
  assert.deepEqual(['grn', 'grns', 'averageAge'].map(key => label('gu', key)), ['આવક પાવતી', 'આવક પાવતી', 'સરેરાશ કેટલા દિવસથી']);
  // The app's 'Latest {{date}}' of an invoice row is 'છેલ્લું {{date}}'; its 'Last active' is 'છેલ્લી કામગીરી'.
  assert.equal(label('gu', 'latestInvoice'), 'છેલ્લું ઇન્વૉઇસ');
  assert.equal(label('gu', 'lastActivity'), 'છેલ્લી કામગીરી');
  // reports.filters.payment, reports.customerActivity.paid, common.pending.
  assert.deepEqual(['payment', 'paid', 'pending'].map(key => label('gu', key)), ['ચુકવણી', 'ચૂકવેલ', 'બાકી']);
  assert.deepEqual(['payment', 'paid', 'pending'].map(key => label('en', key)), ['Payment', 'Paid', 'Pending']);
});

test('rows, summary figures and totals come from the RPC answer and are printed with Indian grouping', () => {
  const grn = build('grn-activity', 'customer', 'en');
  // Newest GRN first by default; no weight column or figure since 2026-10-14.
  assert.deepEqual(grn.rows, [
    ['Z0002', '20-01-2026', '1', '50', '50', ''],
    ['Z0010', '05-01-2026', '2', '100', '40', '2026-7'],
  ]);
  assert.deepEqual(grn.totals, ['Total', '', '3', '150', '90', '']);
  assert.deepEqual(grn.summary, [['GRNs', '2'], ['Quantity', '150'], ['Invoiced', '1']]);
  assert.deepEqual(grn.columns.map(column => column.numeric), [false, false, true, true, true, false]);
  assert.deepEqual(grn.sort, { field: 'date', order: 'desc', label: 'Date (descending)' });

  const invoices = build('invoice-history', 'customer', 'gu');
  assert.deepEqual(invoices.rows, [['2026-7', '31-01-2026', 'Z0010', '1,000.00', '180.00', 'બાકી']]);
  assert.deepEqual(invoices.totals, ['કુલ', '', '', '1,000.00', '180.00', '']);
  assert.deepEqual(invoices.summary, [['ઇન્વૉઇસ', '1'], ['રકમ', '1,000.00'], ['ચૂકવેલ', '0.00'], ['બાકી', '1,000.00']]);

  assert.deepEqual(build('dispatch-activity', 'customer', 'en').rows, [['I0001', '12-01-2026', 'Z0002, Z0010', '3', '12']]);
  assert.deepEqual(build('stock-summary', 'customer', 'en').rows, [
    ['Cumin', 'Z0002', '20-01-2026', 'AT', 'R1', '50'],
    ['Cumin', 'Z0010', '05-01-2026', 'AT', 'R2', '40'],
  ]);
  assert.deepEqual(build('customer-activity', 'customer', 'en').rows[1], ['01-2026', '2', '150', '1', '12', '1,180.00', '90']);
  // Item stock: the whole-list summary of migration 52 when present, otherwise the rows read.
  assert.deepEqual(build('item-stock-summary', 'all', 'en').summary, [['Items', '2'], ['Units in stock', '95'], ['Received quantity', '170']]);
  assert.deepEqual(build('item-stock-summary', 'customer', 'en').summary, [['Items', '2'], ['Units in stock', '95'], ['Received quantity', '170']]);
  assert.deepEqual(build('grn-activity', 'all', 'en').summary, [['GRNs', '3'], ['Customers', '2'], ['Quantity', '900']]);
  assert.equal(formatCell('number', 12345678.456, 'en'), '1,23,45,678.46');
  assert.equal(formatCell('number', 'x', 'en'), '');
  assert.equal(formatCell('date', '2026-01-05T10:00:00+00:00', 'en'), '05-01-2026');
});

test('a requested sort is applied when the report knows the field; anything else gives the default order', () => {
  const quantityAsc = build('grn-activity', 'customer', 'en', { sort: { field: 'quantity', order: 'asc' } });
  assert.deepEqual(quantityAsc.rows.map(row => row[0]), ['Z0002', 'Z0010']);
  const quantityDesc = build('grn-activity', 'customer', 'en', { sort: { field: 'quantity', order: 'desc' } });
  assert.deepEqual(quantityDesc.rows.map(row => row[0]), ['Z0010', 'Z0002']);
  assert.equal(quantityDesc.sort.label, 'Quantity (descending)');
  // GRN numbers compare by their digits: Z0002 before Z0010.
  assert.deepEqual(build('grn-activity', 'customer', 'en', { sort: { field: 'gr_no', order: 'asc' } }).rows.map(row => row[0]), ['Z0002', 'Z0010']);
  // A field of another level or report is not this report's: the default (newest first) applies.
  for (const field of ['customer', 'not_a_field', 'constructor']) {
    const fallback = build('grn-activity', 'customer', 'en', { sort: { field, order: 'asc' } });
    assert.deepEqual(fallback.sort, { field: 'date', order: 'desc', label: 'Date (descending)' });
    assert.deepEqual(fallback.rows.map(row => row[0]), ['Z0002', 'Z0010']);
  }
  // A missing value comes last in either direction.
  for (const order of ['asc', 'desc']) {
    const aging = build('stock-aging', 'customer', 'en', { sort: { field: 'last_dispatch', order } });
    assert.equal(aging.rows[1][6], '', order);
  }
  assert.deepEqual(sortFields(parseReportRequest({ report: 'invoice-history', from: '2026-01-01', to: '2026-01-02' })),
    ['customer', 'invoices', 'amount', 'latest', 'net']);
  assert.equal(build('stock-aging', 'customer', 'gu', { sort: { field: 'stock', order: 'asc' } }).sort.label, 'સ્ટોક (ચઢતા ક્રમમાં)');
  assert.equal(build('stock-aging', 'customer', 'gu', { sort: { field: 'stock', order: 'desc' } }).sort.label, 'સ્ટોક (ઉતરતા ક્રમમાં)');
  // Every default sort names a column of its level.
  for (const report of reportNames) {
    for (const level of ['customer', 'all']) {
      const definition = reportDefinitions[report][level];
      assert.ok(definition.columns.some(column => column.key === definition.defaultSort.field), `${report} ${level}`);
    }
  }
});

test(`a report longer than ${maxReportRows} rows is cut, and says so`, () => {
  const many = { success: true, data: { summary: { total_quantity: 1 }, items: Array.from({ length: 2500 }, (_, index) => ({
    item_name: `Item ${index}`, gr_no: `Z${index}`, grn_date: '2026-01-01', rack: 'R', current_stock: 1, aging_days: index,
  })) } };
  const req = parseReportRequest({ report: 'stock-aging', customer_id: customer });
  const built = buildReport(req, unwrapReportBody(many));
  assert.equal(built.rows.length, maxReportRows);
  assert.equal(built.rowsTotal, 2500);
  assert.equal(built.truncated, true);
  assert.equal(built.rows[0][1], 'Z2499', 'the oldest stock comes first and stays');
  assert.equal(built.totals[4], '2,000', 'the totals row adds up the rows printed');
  const exact = buildReport(req, unwrapReportBody({ data: { items: many.data.items.slice(0, maxReportRows) }, success: true }));
  assert.equal(exact.truncated, false);
  // The item list is read one row past the limit; its count says how many there are.
  const items = { success: true, data: { total_count: 3100, items: Array.from({ length: maxReportRows + 1 }, (_, index) => ({ item_name: `I${index}`, total_stock: 1 })) } };
  const list = buildReport(parseReportRequest({ report: 'item-stock-summary' }), unwrapReportBody(items));
  assert.equal(list.rows.length, maxReportRows);
  assert.equal(list.rowsTotal, 3100);
  assert.equal(list.truncated, true);
  // No rows: no totals row, and the empty text of the report.
  const empty = buildReport(parseReportRequest({ report: 'stock-summary', lang: 'gu' }), unwrapReportBody({ success: true, summary: {}, customers: [] }));
  assert.deepEqual([empty.rows, empty.totals, empty.empty], [[], null, 'હજુ કોઈ સ્ટોક નથી']);
});

test('a refusal in the RPC body becomes 403, an unknown customer 404, anything else 503', () => {
  assert.deepEqual(reportRefusal({ success: false, error: 'Failed to retrieve customer activity summary: Staff access required', error_code: '42501' }),
    { status: 403, message: 'Report not available to this account' });
  assert.deepEqual(reportRefusal({ success: false, error: 'Failed to retrieve stock summary: Staff access required' }).status, 403);
  assert.deepEqual(reportRefusal({ error: 'Access denied: customer not accessible', summary: null, items: [] }).status, 403);
  assert.deepEqual(reportRefusal([{ success: false, error: 'PERMISSION_DENIED: Customer UUID required for non-staff users' }]).status, 403);
  assert.deepEqual(reportRefusal({ success: false, error: 'Customer not found' }), { status: 404, message: 'Customer unavailable' });
  assert.deepEqual(reportRefusal({ success: false, error: 'something broke', error_code: 'XX000' }), { status: 503, message: 'Report data unavailable' });
  assert.deepEqual(reportRefusal({ success: false }), { status: 503, message: 'Report data unavailable' });
  for (const answer of [{ success: true, data: {} }, { summary: {}, dispatches: [] }, null, 'text', [], { success: true, error: 'ignored' }]) {
    assert.equal(reportRefusal(answer), null, JSON.stringify(answer));
  }
  assert.deepEqual(unwrapReportBody({ success: true, data: { items: [1] } }), { items: [1] });
  assert.deepEqual(unwrapReportBody([{ summary: { a: 1 } }]), { summary: { a: 1 } });
  assert.deepEqual(unwrapReportBody({ success: true, summary: {}, by_customer: [] }), { success: true, summary: {}, by_customer: [] });
  assert.equal(unwrapReportBody(null), null);
  // The handler maps the PostgREST error the guard raises (42501) the same way.
  const handler = readFileSync(new URL('../functions/_shared/report-pdf.ts', import.meta.url), 'utf8');
  assert.match(handler, /answer\.error\.code === '42501'\) throw \{ status: 403/);
  assert.match(handler, /const reader = restClient\(internal, Deno\.env\.get\('SUPABASE_ANON_KEY'\)!, \{ authorization: req\.headers\.get\('Authorization'\)! \}\)/);
  assert.match(handler, /const answer = await reader\.rpc\(call\.name, call\.args\);/);
  assert.doesNotMatch(handler, /writer\.rpc|writer\.from\('(?!system_settings)/, 'the server key reads no business data');
  assert.match(handler, /`report\/\$\{request\.report\}\/\$\{request\.customerId \?\? 'all'\}\/\$\{crypto\.randomUUID\(\)\}\.pdf`/);
  assert.match(handler, /createSignedUrl\(path, 3600\)/);
});

const sample = (overrides = {}) => reportHtml({
  title: 'Stock summary', company: 'Fictional Cold Storage', lang: 'en',
  filters: [['Customer', 'Amar Traders'], ['Sort by', 'Stock (descending)'], ['', 'Last updated 12-10-2026 08:00 UTC']],
  summaryTitle: 'Summary', summary: [['Units in stock', '1,23,456'], ['Stock age (days)', '45']],
  columns: [{ label: 'Item', numeric: false }, { label: 'Stock', numeric: true }],
  rows: [['Cumin', '90'], ['Fennel', '5']], totals: ['Total', '95'], empty: 'No stock yet', ...overrides,
});

test('the report HTML has the summary block, right-aligned figures, a totals row, the filters on every page and the font stack', () => {
  const html = sample();
  assert.match(html, /<section class="summary"><h3>Summary<\/h3><dl class="kpis"><div class="kpi"><dt>Units in stock<\/dt><dd>1,23,456<\/dd><\/div>/);
  assert.match(html, /<th class="num">Stock<\/th>/);
  assert.match(html, /<td>Cumin<\/td><td class="num">90<\/td>/);
  assert.match(html, /<tr class="totals"><td>Total<\/td><td class="num">95<\/td><\/tr>/);
  assert.match(html, /\.num\{text-align:right;font-variant-numeric:tabular-nums;/);
  // The filters head the page and are the first header row of the table, which repeats on each page.
  assert.match(html, /<thead><tr class="filters"><th colspan="2"><span class="filter"><strong>Customer:<\/strong> Amar Traders<\/span>/);
  assert.match(html, /thead\{display:table-header-group\}/);
  assert.equal(html.match(/<strong>Sort by:<\/strong> Stock \(descending\)/g).length, 2);
  assert.equal(html.match(/<span class="filter">Last updated 12-10-2026 08:00 UTC<\/span>/g).length, 2);
  assert.match(html, /body\{font:12px [^;]*'Noto Sans Gujarati'[^;]*sans-serif;/);
  assert.match(html, /body\{font:12px 'Liberation Sans','Noto Sans Gujarati',sans-serif;/);
  assert.ok(html.includes("default-src 'none'"));
  assert.ok(!html.includes('class="note"'));
  // Totals come after the last row, in the body: a <tfoot> would repeat them on every page.
  assert.ok(!html.includes('<tfoot'));
  assert.ok(html.indexOf('<td>Fennel</td>') < html.indexOf('<tr class="totals">'));

  const cut = sample({ note: 'Showing 2,000 of 2,500', lang: 'gu' });
  assert.match(cut, /<p class="note">Showing 2,000 of 2,500<\/p><\/body>/);
  assert.match(cut, /<html lang="gu">/);
  const none = sample({ rows: [], totals: null });
  assert.match(none, /<p class="empty">No stock yet<\/p>/);
  assert.ok(!none.includes('<table'));
  assert.ok(!sample({ totals: null }).includes('class="totals"'));
});

test('every value in the report HTML is escaped', () => {
  const attack = '<script>fetch("http://private.internal")</script>';
  const html = sample({ title: attack, company: attack, filters: [[attack, attack]], summaryTitle: attack, summary: [[attack, attack]],
    columns: [{ label: attack, numeric: true }], rows: [[attack]], totals: [attack], note: attack, empty: attack });
  assert.ok(!html.includes('<script>'));
  assert.equal(html.match(/&lt;script&gt;/g).length, 13); // the filters twice, the empty text not at all
  // The four document PDFs keep their layout.
  assert.ok(documentHtml('GRN', 'Fictional Cold Storage', { Number: 'Z1' }, ['Item'], [['Cumin']]).includes('<td>Cumin</td>'));
});

test('the page footer carries the report title without a number and the cut note on every page', async () => {
  const oldDeno = globalThis.Deno;
  globalThis.Deno = { env: { get: () => undefined } };
  try {
    const { createFooterHtml } = await import('../functions/_shared/pdf-renderer-client.ts');
    const footer = createFooterHtml('Fictional Cold Storage', 'સ્ટોકનો સારાંશ', '', 'Showing 2,000 of <2,500>');
    assert.ok(footer.includes('<div class="footer-left">સ્ટોકનો સારાંશ<span class="footer-note">Showing 2,000 of &lt;2,500&gt;</span></div>'));
    assert.ok(footer.includes('<span class="pageNumber"></span>'));
    assert.match(footer, /font-family: [^;]*'Noto Sans Gujarati'/);
    assert.ok(createFooterHtml('W', 'Report', '').includes('<div class="footer-left">Report</div>'));
    assert.ok(createFooterHtml('W', 'GRN', 'Z1').includes('<div class="footer-left">GRN #Z1</div>'));
  } finally { globalThis.Deno = oldDeno; }
});

test('generate-report-pdf is routed for signed-in callers and gets the document PDF environment', () => {
  const router = readFileSync(new URL('../functions/main/index.ts', import.meta.url), 'utf8');
  assert.match(router, /const allowed = new Set\(\[\.\.\.publicFunctions, [^\]]*'generate-report-pdf'[^\]]*\]\);/);
  assert.doesNotMatch(/const publicFunctions = new Set\(\[([^\]]+)\]\)/.exec(router)[1], /generate-report-pdf/);
  assert.deepEqual([...workerEnvNames['generate-report-pdf']].sort(),
    ['JWT_SECRET', 'PDF_RENDERER_URL', 'SUPABASE_ANON_KEY', 'SUPABASE_PUBLIC_URL', 'SUPABASE_REST_URL', 'SUPABASE_SERVICE_ROLE_KEY', 'SUPABASE_STORAGE_URL', 'SUPABASE_URL']);
  const env = { JWT_SECRET: 's', SUPABASE_URL: 'u', SUPABASE_REST_URL: 'r', SUPABASE_STORAGE_URL: 't', SUPABASE_ANON_KEY: 'a', SUPABASE_SERVICE_ROLE_KEY: 'k', SUPABASE_PUBLIC_URL: 'p',
    PDF_RENDERER_URL: 'g', SUPABASE_DB_URL: 'postgresql://x', CENTRAL_ISSUER: 'c', APP_ENV: 'production' };
  assert.deepEqual(Object.keys(Object.fromEntries(workerEnv('generate-report-pdf', env))).sort(),
    ['JWT_SECRET', 'PDF_RENDERER_URL', 'SUPABASE_ANON_KEY', 'SUPABASE_PUBLIC_URL', 'SUPABASE_REST_URL', 'SUPABASE_SERVICE_ROLE_KEY', 'SUPABASE_STORAGE_URL', 'SUPABASE_URL']);
  assert.equal(readFileSync(new URL('../functions/generate-report-pdf/index.ts', import.meta.url), 'utf8'),
    "import { reportPdf } from '../_shared/report-pdf.ts';\nDeno.serve(reportPdf);\n");
});

test('the live schema lists exactly the paths generate-report-pdf writes in expired_generated_documents (migration 53)', () => {
  // The last migration file that defines the function wins, as it does in the database.
  const directory = new URL('../migrations/', import.meta.url);
  const definition = /CREATE (?:OR REPLACE )?FUNCTION warehouse_maintenance\.expired_generated_documents\(/;
  const bodies = readdirSync(directory).filter(name => name.endsWith('.sql')).sort().map(name => readFileSync(new URL(name, directory), 'utf8')).filter(text => definition.test(text));
  assert.ok(bodies.length > 0, 'expired_generated_documents is defined in the migrations');
  const sql = bodies.at(-1);
  const start = sql.search(definition);
  const body = sql.slice(start, sql.indexOf('\n$$;', start));
  const names = /\^report\/\(([a-z|-]+)\)\//.exec(body)[1].split('|');
  assert.deepEqual(names, [...reportNames]);
});

// ---------------------------------------------------------------------------
// status: the app's Paid / Pending choice on the invoice history of one customer
// ---------------------------------------------------------------------------
const invoicePeriod = { from: '2026-01-01', to: '2026-01-31' };
const invoicesRequest = (fields = {}) => parseReportRequest({ report: 'invoice-history', customer_id: customer, ...invoicePeriod, ...fields });

test('status is accepted for the invoice history of one customer as paid or pending, and for no other request', () => {
  assert.equal(invoicesRequest().status, null);
  assert.equal(invoicesRequest({ status: null }).status, null);
  assert.equal(invoicesRequest({ status: undefined }).status, null);
  assert.equal(invoicesRequest({ status: 'paid' }).status, 'paid');
  assert.equal(invoicesRequest({ status: 'pending' }).status, 'pending');
  assert.deepEqual(invoicesRequest({ status: 'pending', lang: 'gu', sort: { field: 'net', order: 'asc' } }), {
    report: 'invoice-history', customerId: customer, from: '2026-01-01', to: '2026-01-31', sort: { field: 'net', order: 'asc' }, lang: 'gu', status: 'pending',
    invoicing: null, bucket: null, search: null,
  });

  const value = "status must be 'paid' or 'pending'";
  const scope = 'status is only for the invoice history of one customer';
  for (const status of ['', 'all', 'Paid', 'PAID', 'unpaid', ' paid', 'paid ', 0, 1, true, false, {}, ['paid'], '<b>x</b>']) {
    rejects({ report: 'invoice-history', customer_id: customer, ...invoicePeriod, status }, value);
  }
  // Without a customer, or on any other report, status is refused, with either value.
  for (const status of ['paid', 'pending']) {
    rejects({ report: 'invoice-history', ...invoicePeriod, status }, scope);
    rejects({ report: 'invoice-history', customer_id: null, ...invoicePeriod, status }, scope);
    for (const report of reportNames.filter(name => name !== 'invoice-history')) {
      const period = periodReports.has(report) ? invoicePeriod : {};
      rejects({ report, ...period, status }, scope);
      rejects({ report, customer_id: customer, ...period, status }, scope);
    }
  }
  rejects({ report: 'stock-summary', status: 'bogus' }, scope);
  // The refusal is the fixed message and nothing else: the value sent is not echoed.
  assert.throws(() => parseReportRequest({ report: 'invoice-history', customer_id: customer, ...invoicePeriod, status: 'secret-value-4711' }),
    error => { assert.deepEqual(error, { status: 400, message: value }); return true; });
  assert.throws(() => parseReportRequest({ report: 'stock-summary', status: 'secret-value-4711' }),
    error => { assert.deepEqual(error, { status: 400, message: scope }); return true; });
  // Other keys are still unknown, with the message the app relies on.
  for (const key of ['Status', 'payment', 'payment_status', 'statuses', 'Invoicing', 'invoiced', 'aging_bucket', 'buckets', 'Search', 'search_query', 'query']) {
    rejects({ report: 'invoice-history', customer_id: customer, ...invoicePeriod, [key]: 'paid' }, 'Unknown field in report request');
  }
  rejects({ report: 'stock-summary', extra: 1 }, 'Unknown field in report request');
  // A request without status is what it was, plus status: null (and the three other choices, also null).
  assert.deepEqual(Object.keys(invoicesRequest()).sort(), ['bucket', 'customerId', 'from', 'invoicing', 'lang', 'report', 'search', 'sort', 'status', 'to']);
});

// One customer's invoices as the RPC answers since migration 61 (net_total is the invoice's total, which already holds its tax):
// five invoices, three paid and two pending, with amounts that have paise, and the RPC's own summary over all five.
// Paid: 1,600.50 (tax 288.09). Pending: 2,750.00 (tax 495.00). Together 4,350.50 (tax 783.09).
const mixedInvoices = { success: true, data: {
  summary: { total_invoices: 5, total_amount: 4350.5, net_amount: 4350.5, paid_amount: 1600.5, pending_amount: 2750 },
  invoices: [
    { invoice_number: '2026-0005', invoice_date: '2026-01-30', grn_ref: 'Z0005', total: 100, tax_amount: 18, net_total: 100, payment_status: { status: 'paid' } },
    { invoice_number: '2026-0004', invoice_date: '2026-01-28', grn_ref: 'Z0004', total: 750, tax_amount: 135, net_total: 750, payment_status: { status: 'pending' } },
    { invoice_number: '2026-0003', invoice_date: '2026-01-20', grn_ref: 'Z0003', total: 500.5, tax_amount: 90.09, net_total: 500.5, payment_status: { status: 'paid' } },
    { invoice_number: '2026-0002', invoice_date: '2026-01-12', grn_ref: 'Z0002', total: 2000, tax_amount: 360, net_total: 2000, payment_status: { status: 'pending' } },
    { invoice_number: '2026-0001', invoice_date: '2026-01-05', grn_ref: 'Z0001', total: 1000, tax_amount: 180, net_total: 1000, payment_status: { status: 'paid' } },
  ] } };
const NOW = '2026-10-12T08:00:00.000Z';
/** The document as the handler makes it: request, report, header choices and HTML. */
function invoiceDocument(lang, fields = {}, body = mixedInvoices) {
  const req = invoicesRequest({ lang, ...fields });
  const built = buildReport(req, unwrapReportBody(body));
  const filters = reportFilters(req, 'Amar Traders', built, NOW);
  const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang, filters, summaryTitle: label(lang, 'summary'), summary: built.summary,
    columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
  return { built, filters, html };
}
const invoiceNumbers = built => built.rows.map(row => row[0]);

test('with status paid only the paid invoices are listed, and the totals and the summary are theirs', () => {
  const { built, filters, html } = invoiceDocument('en', { status: 'paid' });
  assert.deepEqual(invoiceNumbers(built), ['2026-0005', '2026-0003', '2026-0001']);
  assert.deepEqual(built.rows.map(row => row[5]), ['Paid', 'Paid', 'Paid']);
  assert.deepEqual(built.totals, ['Total', '', '', '1,600.50', '288.09', '']);
  // Every figure is over the three listed invoices, not the RPC's five (5, 4,350.50, 1,600.50, 2,750.00).
  assert.deepEqual(built.summary, [['Invoices', '3'], ['Amount', '1,600.50'], ['Paid', '1,600.50'], ['Pending', '0.00']]);
  assert.equal(built.rowsTotal, 3);
  assert.equal(built.truncated, false);
  // The document says it is filtered: one more line where the customer and the period are named.
  assert.deepEqual(filters, [['Customer', 'Amar Traders'], ['Period', '01-01-2026 – 31-01-2026'], ['Payment', 'Paid'],
    ['Sort by', 'Date (descending)'], ['', 'Last updated 12-10-2026 13:30 IST']]);
  assert.equal(html.match(/<span class="filter"><strong>Payment:<\/strong> Paid<\/span>/g).length, 2, 'under the title and in the header row of the table');
  assert.ok(html.indexOf('<strong>Period:</strong>') < html.indexOf('<strong>Payment:</strong>'));
  assert.ok(html.indexOf('<strong>Payment:</strong>') < html.indexOf('<strong>Sort by:</strong>'));
  for (const number of ['2026-0005', '2026-0003', '2026-0001']) assert.ok(html.includes(`<td>${number}</td>`), number);
  for (const number of ['2026-0004', '2026-0002']) assert.ok(!html.includes(number), `${number} is not listed`);
  assert.ok(html.includes('<tr class="totals"><td>Total</td><td></td><td></td><td class="num">1,600.50</td><td class="num">288.09</td><td></td></tr>'));
  assert.ok(html.includes('<div class="kpi"><dt>Invoices</dt><dd>3</dd></div><div class="kpi"><dt>Amount</dt><dd>1,600.50</dd></div>'));
});

test('with status pending only the pending invoices are listed, and the totals and the summary are theirs', () => {
  const { built, filters, html } = invoiceDocument('en', { status: 'pending' });
  assert.deepEqual(invoiceNumbers(built), ['2026-0004', '2026-0002']);
  assert.deepEqual(built.rows.map(row => row[5]), ['Pending', 'Pending']);
  assert.deepEqual(built.totals, ['Total', '', '', '2,750.00', '495.00', '']);
  assert.deepEqual(built.summary, [['Invoices', '2'], ['Amount', '2,750.00'], ['Paid', '0.00'], ['Pending', '2,750.00']]);
  assert.deepEqual(filters[2], ['Payment', 'Pending']);
  assert.equal(html.match(/<span class="filter"><strong>Payment:<\/strong> Pending<\/span>/g).length, 2);
  for (const number of ['2026-0003', '2026-0001', '2026-0005']) assert.ok(!html.includes(number), `${number} is not listed`);
  assert.ok(html.includes('<tr class="totals"><td>Total</td><td></td><td></td><td class="num">2,750.00</td><td class="num">495.00</td><td></td></tr>'));
});

test('the Gujarati document names the choice with the app\'s words and lists the same invoices', () => {
  const paid = invoiceDocument('gu', { status: 'paid' });
  assert.deepEqual(invoiceNumbers(paid.built), ['2026-0005', '2026-0003', '2026-0001']);
  assert.deepEqual(paid.built.rows.map(row => row[5]), ['ચૂકવેલ', 'ચૂકવેલ', 'ચૂકવેલ']);
  assert.deepEqual(paid.built.totals, ['કુલ', '', '', '1,600.50', '288.09', '']);
  assert.deepEqual(paid.built.summary, [['ઇન્વૉઇસ', '3'], ['રકમ', '1,600.50'], ['ચૂકવેલ', '1,600.50'], ['બાકી', '0.00']]);
  assert.deepEqual(paid.filters[2], ['ચુકવણી', 'ચૂકવેલ']);
  assert.equal(paid.html.match(/<span class="filter"><strong>ચુકવણી:<\/strong> ચૂકવેલ<\/span>/g).length, 2);
  assert.match(paid.html, /<html lang="gu">/);
  const pending = invoiceDocument('gu', { status: 'pending' });
  assert.deepEqual(invoiceNumbers(pending.built), ['2026-0004', '2026-0002']);
  assert.deepEqual(pending.built.rows.map(row => row[5]), ['બાકી', 'બાકી']);
  assert.deepEqual(pending.built.totals, ['કુલ', '', '', '2,750.00', '495.00', '']);
  assert.deepEqual(pending.built.summary, [['ઇન્વૉઇસ', '2'], ['રકમ', '2,750.00'], ['ચૂકવેલ', '0.00'], ['બાકી', '2,750.00']]);
  assert.deepEqual(pending.filters[2], ['ચુકવણી', 'બાકી']);
  assert.equal(pending.html.match(/<span class="filter"><strong>ચુકવણી:<\/strong> બાકી<\/span>/g).length, 2);
});

test('without status the invoice history lists every invoice, adds its amounts up from the totals listed and prints no payment line', () => {
  for (const [lang, expectedSummary] of [['en', [['Invoices', '5'], ['Amount', '4,350.50'], ['Paid', '1,600.50'], ['Pending', '2,750.00']]],
    ['gu', [['ઇન્વૉઇસ', '5'], ['રકમ', '4,350.50'], ['ચૂકવેલ', '1,600.50'], ['બાકી', '2,750.00']]]]) {
    for (const fields of [{}, { status: null }]) {
      const { built, filters, html } = invoiceDocument(lang, fields);
      assert.deepEqual(invoiceNumbers(built), ['2026-0005', '2026-0004', '2026-0003', '2026-0002', '2026-0001']);
      assert.deepEqual(built.totals.slice(3, 5), ['4,350.50', '783.09']);
      assert.deepEqual(built.summary, expectedSummary, lang);
      assert.deepEqual(filters.map(([key]) => key), [label(lang, 'customer'), label(lang, 'period'), label(lang, 'sortBy'), ''], 'no payment line');
      assert.ok(!html.includes(label(lang, 'payment')), `${lang}: the document does not mention the payment choice`);
    }
  }
});

test('status works with a sort, puts an invoice of no known status word under Pending, and the summary covers a cut table', () => {
  const sorted = invoiceDocument('en', { status: 'paid', sort: { field: 'net', order: 'asc' } });
  assert.deepEqual(invoiceNumbers(sorted.built), ['2026-0005', '2026-0003', '2026-0001']);
  // The app still sends 'net' for the amount sort; it sorts by the amount column, which the report then names.
  assert.deepEqual(sorted.filters[3], ['Sort by', 'Amount (ascending)']);
  const largest = invoiceDocument('en', { status: 'pending', sort: { field: 'net', order: 'desc' } });
  assert.deepEqual(invoiceNumbers(largest.built), ['2026-0002', '2026-0004']);
  // An invoice whose status word is neither paid nor pending is worked out as the app does (invoicePayment.ts): with no payment it is
  // Pending for its whole total, so it is listed without a choice and under Pending, never under Paid.
  const odd = { success: true, data: { summary: { total_invoices: 6 }, invoices: [
    ...mixedInvoices.data.invoices,
    { invoice_number: '2026-0006', invoice_date: '2026-01-31', grn_ref: 'Z0006', total: 10, tax_amount: 0, net_total: 10, payment_status: { status: 'void' } },
    { invoice_number: '2026-0007', invoice_date: '2026-01-31', grn_ref: 'Z0007', total: 10, tax_amount: 0, net_total: 10 },
  ] } };
  assert.equal(invoiceDocument('en', {}, odd).built.rows.length, 7);
  assert.deepEqual(invoiceNumbers(invoiceDocument('en', { status: 'paid' }, odd).built), ['2026-0005', '2026-0003', '2026-0001']);
  assert.deepEqual(invoiceNumbers(invoiceDocument('en', { status: 'pending' }, odd).built), ['2026-0006', '2026-0007', '2026-0004', '2026-0002']);
  assert.deepEqual(invoiceDocument('en', { status: 'pending' }, odd).built.summary, [['Invoices', '4'], ['Amount', '2,770.00'], ['Paid', '0.00'], ['Pending', '2,770.00']]);
  assert.deepEqual(invoiceDocument('en', {}, odd).built.summary.slice(1), [['Amount', '4,370.50'], ['Paid', '1,600.50'], ['Pending', '2,770.00']]);
  // 2,100 paid invoices of 1.00 and 100 pending ones: the table is cut at the limit, the summary and the count still cover all the paid ones.
  const many = { success: true, data: { summary: { total_invoices: 2200, net_amount: 2200, paid_amount: 2100, pending_amount: 100 }, invoices: [
    ...Array.from({ length: 2100 }, (_, index) => ({ invoice_number: `P${index}`, invoice_date: '2026-01-05', grn_ref: 'Z', total: 1, tax_amount: 0, net_total: 1, payment_status: { status: 'paid' } })),
    ...Array.from({ length: 100 }, (_, index) => ({ invoice_number: `Q${index}`, invoice_date: '2026-01-06', grn_ref: 'Z', total: 1, tax_amount: 0, net_total: 1, payment_status: { status: 'pending' } })),
  ] } };
  const cutPaid = invoiceDocument('en', { status: 'paid' }, many).built;
  assert.equal(cutPaid.rows.length, maxReportRows);
  assert.equal(cutPaid.rowsTotal, 2100);
  assert.equal(cutPaid.truncated, true);
  assert.deepEqual(cutPaid.summary, [['Invoices', '2,100'], ['Amount', '2,100.00'], ['Paid', '2,100.00'], ['Pending', '0.00']]);
  const wholePending = invoiceDocument('en', { status: 'pending' }, many).built;
  assert.equal(wholePending.rows.length, 100);
  assert.equal(wholePending.truncated, false);
  assert.deepEqual(wholePending.summary, [['Invoices', '100'], ['Amount', '100.00'], ['Paid', '0.00'], ['Pending', '100.00']]);
});

test('the handler takes the header choices from reportFilters and reports status in the answer only when it is set', () => {
  const handler = readFileSync(new URL('../functions/_shared/report-pdf.ts', import.meta.url), 'utf8');
  assert.match(handler, /const filters = reportFilters\(request, customerName, report, now\);/);
  assert.match(handler, /if \(request\.status\) document\.status = request\.status;/);
  // The RPC is still called as the caller, with the arguments it had: status filters after the answer, no new privilege.
  const one = invoicesRequest({ status: 'paid' });
  assert.deepEqual(reportLevel(one).rpc(one), { name: 'get_customer_invoice_summary', args: { p_customer_uuid: customer, p_from_date: '2026-01-01', p_to_date: '2026-01-31' } });
  assert.deepEqual(reportLevel(one).rpc(one), reportLevel(invoicesRequest()).rpc(invoicesRequest()));
});

// sha256 of the complete report HTML of every fixture above, both levels and both languages, with a fixed clock. A change to the
// document markup or wording changes the hashes on purpose: read the HTML diff, then re-take the hashes (run the test with
// REPORT_HTML_PRINT=1 to print the new table).
const baselineHtml = {
  'grn-activity/customer/en': '1306c1412648d93deb2f1d072704f8fd4ba598a1a844c892f84244762e5da781',
  'grn-activity/customer/gu': '01235510bad7d19a3d666c793586ca9c6fc614acff99ba8f11daba4cbc07eea3',
  'grn-activity/all/en': '5d93410bb47bd6e10b7b2f5df264b66fdc9dba5665deb89d8aa70a79005c06ea',
  'grn-activity/all/gu': '16fa0e432b42bf19fa2c78c1260eab4560eff0398310ffc945fce950b21fa551',
  'dispatch-activity/customer/en': '3c2348890c6b03e6d92860be4894b9e6adf2a596bfc55d1549cf754885868473',
  'dispatch-activity/customer/gu': '8252319ee00f608e7bde95a1d8b1fb8ef22a8e97ed47a5aba5ea8cac49083967',
  'dispatch-activity/all/en': '78cf72ca3695b64a824233e5b8813a66f5c99fdbffc2f71de160f8539d6005be',
  'dispatch-activity/all/gu': '36de38d6486aaec4bfb32daa1e44502a0f10c7e9a4a4573238f23bc62b93562b',
  'invoice-history/customer/en': '05a927f36f680eea340f109923458f770dc6e82d11fcc23bfb898b4321154404',
  'invoice-history/customer/gu': '28417f33d60a85a443ef87ebda2ad49044c5ae9bd98cff12723e448717261d3e',
  'invoice-history/all/en': 'd25de594eb4336908f4487dba89c57a87a8e21a0e90624e5d8dd8096f4ff4630',
  'invoice-history/all/gu': 'd66705e0cf687778db062fe94bca379b773280d336f918d75888e46dae068800',
  'stock-summary/customer/en': '3da19eaac7f8ee61971b7de6922c4b268d8b2d81e5ef2375c6a4ebb617b86f56',
  'stock-summary/customer/gu': 'a13f0c20d3d6055dc15208d6d37eca7d984df14593969f0224b0127ccbbd8aad',
  'stock-summary/all/en': 'f1b2644b22ebf059af601744eca9906a8623ba5274317f30b8f6f030836efb62',
  'stock-summary/all/gu': '30d8008f9511390b4d14b49b7373c04b33d89eb56af78e039746539b1fddb28f',
  'stock-aging/customer/en': 'a7cb7751989135868dc7f083c95a678e9528e1b1d4ee01dd3a88bff6a2619c0d',
  'stock-aging/customer/gu': '6e4f1130ee353d7da8f7f85e80562ca9dfd5d7e97ed9ad9fb6cf3152a093ff3c',
  'stock-aging/all/en': '172564fb39d715782d77469012adf45bcc74a45693bdef3f6025217abefa30eb',
  'stock-aging/all/gu': 'f54a1253203c12c7f039a358d2de4321848736d7fab37fe85a77e968a469ff73',
  'item-stock-summary/customer/en': '4788fe4083debb66bd36fe3b29dc9a1711e348f8fde74ff5ba946e9229767fea',
  'item-stock-summary/customer/gu': '76819733a1321755fcb79e0e0bef962959ab286a02e093858f8006dc8819bab3',
  'item-stock-summary/all/en': 'ffd6998f6f935f034c5af591ab0b7351e63e25278ac37520e3732c7a7f8ee01e',
  'item-stock-summary/all/gu': 'a26b93772bea56d38b2e190972098ff38345280b1ed32dfd9f225d9ad0b3c782',
  'customer-activity/customer/en': '8ce80664b5d057c6570e3540f88f933a74029cbf27f9393b48153d1f4566b646',
  'customer-activity/customer/gu': '4e6b45be7898879abcef458be1d9025670712c00f9dedaed67c6ec1c7816d075',
  'customer-activity/all/en': 'a4c0459d5547148b9b28769b1dfe93bb6a88c725a1da29ab243eff90a77f8324',
  'customer-activity/all/gu': '2fc67a899182ab8db08bddfae4cdb953d96b25c9406f7161010128c8607a635d',
};

test('every fixture prints the report HTML pinned by its hash', () => {
  let compared = 0;
  const seen = {};
  for (const report of reportNames) {
    for (const level of ['customer', 'all']) {
      for (const lang of ['en', 'gu']) {
        const period = periodReports.has(report) ? { from: '2026-01-01', to: '2026-01-31' } : {};
        const req = parseReportRequest({ report, lang, ...period, ...(level === 'customer' ? { customer_id: customer } : {}) });
        const built = buildReport(req, unwrapReportBody(fixtures[report][level]));
        const filters = reportFilters(req, level === 'customer' ? 'Amar Traders' : null, built, NOW);
        const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang, filters, summaryTitle: label(lang, 'summary'), summary: built.summary,
          columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
        const key = `${report}/${level}/${lang}`;
        assert.equal(html.split(label(lang, 'updated', { time: '12-10-2026 13:30 IST' })).length - 1, 2, `${key} holds the time stamp twice`);
        seen[key] = createHash('sha256').update(html).digest('hex');
        compared += 1;
      }
    }
  }
  if (process.env.REPORT_HTML_PRINT) console.log(Object.entries(seen).map(([key, hash]) => `  '${key}': '${hash}',`).join('\n'));
  assert.equal(compared, 28);
  assert.deepEqual(seen, baselineHtml);
});

test('no report PDF prints a weight', () => {
  // Each part protects one thing, although the RPC answers still carry weights. Labels: no column label or summary label of any
  // document says weight or kg (a label that came back). Shape: every row and totals row is as wide as the columns (the table
  // stays aligned); it cannot fail on a weight cell by itself because buildReport maps the level's columns, so the two
  // all-customers levels, which had a weight cell, also have their exact rows and totals checked below (a cell that came back).
  const words = /weight|kg|વજન|કિલો/i;
  for (const report of reportNames) {
    for (const level of ['customer', 'all']) {
      for (const lang of ['en', 'gu']) {
        const document = build(report, level, lang);
        const where = `${report}/${level}/${lang}`;
        assert.deepEqual(document.columns.map(column => column.label).filter(text => words.test(text)), [], where);
        assert.deepEqual(document.summary.map(figure => figure[0]).filter(text => words.test(text)), [], where);
        for (const row of document.rows) assert.equal(row.length, document.columns.length, where);
        if (document.totals) assert.equal(document.totals.length, document.columns.length, where);
      }
    }
  }
  assert.deepEqual(build('grn-activity', 'all', 'en').rows, [['Bharat Foods', '2', '800', '15-01-2026'], ['Amar Traders', '1', '100', '10-01-2026']]);
  assert.deepEqual(build('grn-activity', 'all', 'en').totals, ['Total', '3', '900', '']);
  assert.deepEqual(build('stock-summary', 'all', 'en').rows, [['Amar Traders', '1', '2', '90']]);
  assert.deepEqual(build('stock-summary', 'all', 'en').totals, ['Total', '', '2', '90']);
});

test('a sort on weight is no longer known: the default order applies, and no sortable column is called weight', () => {
  const defaults = { 'grn-activity/customer': 'date', 'grn-activity/all': 'quantity', 'stock-summary/customer': 'item', 'stock-summary/all': 'stock' };
  for (const [key, field] of Object.entries(defaults)) {
    const [report, level] = key.split('/');
    const requested = build(report, level, 'en', { sort: { field: 'weight', order: 'desc' } });
    const plain = build(report, level, 'en');
    assert.equal(requested.sort.field, field, key);
    assert.deepEqual(requested.sort, plain.sort, key);
    assert.deepEqual(requested.rows, plain.rows, key);
    const period = periodReports.has(report) ? { from: '2026-01-01', to: '2026-01-31' } : {};
    const request = parseReportRequest({ report, ...period, ...(level === 'customer' ? { customer_id: customer } : {}) });
    assert.ok(!sortFields(request).includes('weight'), key);
  }
});

test('the dispatch activity summary of one customer has two figures, with no weight', () => {
  assert.deepEqual(build('dispatch-activity', 'customer', 'en').summary, [['Dispatches', '1'], ['Units dispatched', '12']]);
  assert.deepEqual(build('dispatch-activity', 'customer', 'gu').summary, [['જાવક', '1'], ['જાવકના નંગ', '12']]);
});

test('the label table holds no weight or kg label, and the GRN document PDF says Kg each for the weight of one package', () => {
  assert.ok(!labelKeys.includes('weight'));
  assert.ok(!labelKeys.includes('kg'));
  const source = readFileSync(new URL('../functions/_shared/document-pdf.ts', import.meta.url), 'utf8');
  assert.match(source, /columns = \['Item','Packaging','Quantity','Stock','Kg each','Rack','Mark'\];/);
  assert.ok(!source.includes("'Weight'"));
  // The row array keeps the weight of one package between the stock and the rack, as it is read, not multiplied by the quantity.
  // WH-605: a per-unit item prints an em dash (tests/grn-pdf-track-weight.test.mjs); a weighed line still prints kgEach(line.weight).
  assert.ok(source.includes('rows = details.data?.map(line => {'));
  assert.ok(source.includes('return [line.item_name,line.packaging,line.qty,line.stock,kgEach(item?.track_weight === false ? 0 : line.weight),line.rack,line.package_mark];'));
  assert.doesNotMatch(source, /line\.qty\s*\*\s*line\.weight|line\.weight\s*\*\s*line\.qty/);
});

// ---------------------------------------------------------------------------
// The stock aging PDF says what the app's screen says about the oldest stock
// ---------------------------------------------------------------------------
// The app's screen (app/reports/stock-aging.tsx) shows the count of the '364+' bucket of the answer, a count of stock lines
// (by_bucket['364+'].item_count), the same figure as its red bar. The answers below give every neighbouring figure a different
// value: 3 items in the bucket, 2 items over 365 days, 120 bags over 365 days, 320 bags in the bucket.
const oldestBuckets = {
  '0-120': { item_count: 1, total_quantity: 100, percentage: 20 }, '121-240': { item_count: 0, total_quantity: 0, percentage: 0 },
  '241-364': { item_count: 1, total_quantity: 80, percentage: 20 }, '364+': { item_count: 3, total_quantity: 320, percentage: 60 },
};
const agingOldest = {
  customer: { success: true, data: { summary: { total_items: 5, total_quantity: 500, average_age_days: 300, items_over_365_days: 2, qty_over_365_days: 120 },
    by_bucket: oldestBuckets, items: [] } },
  all: { success: true, data: { summary: { total_customers: 2, total_items: 5, total_quantity: 500, average_age_days: 300, items_over_365_days: 2, qty_over_365_days: 120 },
    by_bucket: oldestBuckets, by_customer: [
      { customer_name: 'Amar Traders', total_stock: 300, average_age_days: 320, items_over_365_days: 1 },
      { customer_name: 'Bharat Foods', total_stock: 200, average_age_days: 270, items_over_365_days: 1 },
    ] } },
};
const aging = (level, lang, answer = agingOldest) => {
  const body = unwrapReportBody(answer[level]);
  const req = parseReportRequest({ report: 'stock-aging', lang, ...(level === 'customer' ? { customer_id: customer } : {}) });
  const built = buildReport(req, body);
  const filters = reportFilters(req, level === 'customer' ? 'Amar Traders' : null, built, NOW);
  const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang, filters, summaryTitle: label(lang, 'summary'), summary: built.summary,
    columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
  return { built, html };
};

test('the stock aging PDF prints the line count of the 364+ bucket as lots, not the bags over 365 days', () => {
  // The RPC counts the bucket with COUNT(*) over stock lines, so both PDFs say lots (SR-04), as the app's overview tile does.
  assert.equal(label('en', 'lotsOver364'), 'Lots over 364 days');
  assert.equal(label('gu', 'lotsOver364'), '૩૬૪ દિવસથી વધુ જૂના જથ્થા');
  assert.ok(!labelKeys.includes('itemsOver364'));
  const one = { en: aging('customer', 'en'), gu: aging('customer', 'gu') };
  assert.deepEqual(one.en.built.summary, [['Units in stock', '500'], ['Average age (days)', '300'], ['Lots over 364 days', '3']]);
  assert.deepEqual(one.gu.built.summary, [['સ્ટોકમાં નંગ', '500'], ['સરેરાશ કેટલા દિવસથી (દિવસ)', '300'], ['૩૬૪ દિવસથી વધુ જૂના જથ્થા', '3']]);
  assert.ok(one.en.html.includes('<div class="kpi"><dt>Lots over 364 days</dt><dd>3</dd></div>'));
  assert.ok(one.gu.html.includes('<div class="kpi"><dt>૩૬૪ દિવસથી વધુ જૂના જથ્થા</dt><dd>3</dd></div>'));
  // Not the bags over 365 days (120), not the items over 365 days (2), not the bags in the bucket (320), and no "Over 1 year" tile.
  for (const html of [one.en.html, one.gu.html]) {
    assert.ok(!html.includes('<dd>120</dd>') && !html.includes('<dd>2</dd>') && !html.includes('<dd>320</dd>'));
    assert.ok(!html.includes('Over 1 year') && !html.includes('૧ વર્ષથી વધુ'));
  }
  // The all-customers level reads the same place of its answer.
  const all = { en: aging('all', 'en'), gu: aging('all', 'gu') };
  assert.deepEqual(all.en.built.summary, [['Customers', '2'], ['Units in stock', '500'], ['Average age (days)', '300'], ['Lots over 364 days', '3']]);
  assert.deepEqual(all.gu.built.summary, [['વેપારીઓ', '2'], ['સ્ટોકમાં નંગ', '500'], ['સરેરાશ કેટલા દિવસથી (દિવસ)', '300'], ['૩૬૪ દિવસથી વધુ જૂના જથ્થા', '3']]);
  assert.ok(all.en.html.includes('<div class="kpi"><dt>Lots over 364 days</dt><dd>3</dd></div>'));
  // Its table keeps the per-customer count of items over 365 days under 'Over 1 year' (the answer has no per-customer bucket count).
  assert.deepEqual(all.en.built.columns.map(column => column.label), ['Customer', 'Stock', 'Average age (days)', 'Over 1 year']);
  assert.deepEqual(all.en.built.rows.map(row => row[3]), ['1', '1']);
  assert.deepEqual(all.en.built.totals, ['Total', '500', '', '2']);
  // A bucket the answer does not hold is 0, as on the screen: the figure never falls back to the bags over 365 days.
  for (const level of ['customer', 'all']) {
    const without = structuredClone(agingOldest);
    delete without[level].data.by_bucket;
    assert.equal(aging(level, 'en', without).built.summary.at(-1)[1], '0', level);
    const empty = structuredClone(agingOldest);
    empty[level].data.by_bucket = {};
    assert.equal(aging(level, 'en', empty).built.summary.at(-1)[1], '0', level);
  }
});

test('the source comments of report-labels.ts point at app keys that exist', () => {
  const source = readFileSync(new URL('../functions/_shared/report-labels.ts', import.meta.url), 'utf8');
  for (const gone of ['reports.period.dateRange', 'reports.dispatchActivity.customersWithDispatches', 'reports.stockSummary.unitsInStock',
    'reports.stockSummary.itemsInStorage', 'reports.stockSummary.customersWithStock', 'reports.stockAging.overOneYear']) {
    assert.ok(!source.includes(gone), `${gone} no longer exists in the app`);
  }
  assert.match(source, /dateRange: .*\/\/ filters\.chip\.dateBetween/);
  assert.equal(source.split('(wording kept from an earlier app version)').length - 1, 5);
  assert.match(source, /lotsOver364: .*\/\/ reports\.stockAging\.lotsOver364/);
});

// ---------------------------------------------------------------------------
// Invoice amounts are the invoice's total (migration 61), with or without the migration
// ---------------------------------------------------------------------------
// Three invoices of one customer, as a database WITHOUT migration 61 answers them: net_total is total + labour + tax - discount
// (labour, tax and discount counted a second time) and the summary's net, paid and pending are sums of those. The same three
// invoices as a database WITH migration 61 answers them: net_total is the total. 109 pending, 111 and 14 (the worked example:
// 1 bag, charge 10, labour 2.50, tax 5%, total 14, old net 17.50) paid; together 234, paid 125, pending 109.
const threeInvoices = (net, summary) => ({ success: true, data: { summary: { total_invoices: 3, total_amount: 234, ...summary }, invoices: [
  { invoice_number: '2026-6103', invoice_date: '2026-10-12', grn_ref: 'G3', total: 109, labour: 12, tax_amount: 17, discount: 0, net_total: net(138, 109), payment_status: { status: 'pending' } },
  { invoice_number: '2026-6102', invoice_date: '2026-10-05', grn_ref: 'G2', total: 111, labour: 12, tax_amount: 6, discount: 7.5, net_total: net(121.5, 111), payment_status: { status: 'paid' } },
  { invoice_number: '2026-6101', invoice_date: '2026-09-20', grn_ref: 'G1', total: 14, labour: 2.5, tax_amount: 1, discount: 0, net_total: net(17.5, 14), payment_status: { status: 'paid' } },
] } });
const withMigration61 = threeInvoices((old, total) => total, { net_amount: 234, paid_amount: 125, pending_amount: 109 });

test('the invoice history of one customer prints the amounts from the invoices\' totals', () => {
  const built = invoiceDocument('en', {}, withMigration61).built;
  assert.deepEqual(built.columns.map(column => column.label), ['Invoice number', 'Date', 'GRN', 'Amount', 'Tax', 'Status']);
  assert.deepEqual(built.rows, [
    ['2026-6103', '12-10-2026', 'G3', '109.00', '17.00', 'Pending'],
    ['2026-6102', '05-10-2026', 'G2', '111.00', '6.00', 'Paid'],
    ['2026-6101', '20-09-2026', 'G1', '14.00', '1.00', 'Paid'],
  ]);
  assert.deepEqual(built.totals, ['Total', '', '', '234.00', '24.00', '']);
  // Amount, paid and pending are worked out from the totals listed (125.00 + 109.00 = 234.00), not taken from the RPC's summary.
  assert.deepEqual(built.summary, [['Invoices', '3'], ['Amount', '234.00'], ['Paid', '125.00'], ['Pending', '109.00']]);
  assert.ok(invoiceDocument('en', {}, withMigration61).html.includes('<td class="num">14.00</td>'), 'the worked example is 14.00');
  // With a choice the figures cover the listed invoices only.
  assert.deepEqual(invoiceDocument('en', { status: 'paid' }, withMigration61).built.summary,
    [['Invoices', '2'], ['Amount', '125.00'], ['Paid', '125.00'], ['Pending', '0.00']]);
  assert.deepEqual(invoiceDocument('en', { status: 'pending' }, withMigration61).built.summary,
    [['Invoices', '1'], ['Amount', '109.00'], ['Paid', '0.00'], ['Pending', '109.00']]);
});

test('the invoice history of all customers prints total_amount once, as the amount', () => {
  const answer = { success: true, data: { summary: { total_invoices: 4, total_customers: 2, total_amount: 502, net_amount: 502 }, by_customer: [
    { customer_name: 'Amar Traders', invoice_count: 3, total_amount: 323, net_amount: 323, latest_invoice_date: '2026-10-12' },
    { customer_name: 'Bharat Foods', invoice_count: 1, total_amount: 179, net_amount: 179, latest_invoice_date: '2026-10-08' },
  ] } };
  const req = parseReportRequest({ report: 'invoice-history', ...invoicePeriod });
  const after = buildReport(req, unwrapReportBody(answer));
  assert.deepEqual(after.columns.map(column => column.label), ['Customer', 'Invoices', 'Amount', 'Latest invoice']);
  assert.deepEqual(after.rows, [['Amar Traders', '3', '323.00', '12-10-2026'], ['Bharat Foods', '1', '179.00', '08-10-2026']]);
  assert.deepEqual(after.totals, ['Total', '4', '502.00', '']);
  assert.deepEqual(after.summary, [['Invoices', '4'], ['Customers', '2'], ['Amount', '502.00']]);
});

test('the app\'s net sort of the invoice history is still accepted at both levels and sorts by the amount', () => {
  // The amounts are 100, 750, 500.50, 2,000 and 1,000.00 (numbers 0005, 0004, 0003, 0002, 0001): the amount order differs from the date order.
  const byAmount = ['2026-0005', '2026-0003', '2026-0004', '2026-0001', '2026-0002'];
  const amountAsc = invoiceDocument('en', { sort: { field: 'amount', order: 'asc' } });
  assert.deepEqual(invoiceNumbers(amountAsc.built), byAmount);
  for (const [order, expected] of [['asc', byAmount], ['desc', [...byAmount].reverse()]]) {
    const net = invoiceDocument('en', { sort: { field: 'net', order } });
    assert.deepEqual(invoiceNumbers(net.built), expected, order);
    // The report names the column it sorted by, and says so in the header and in the answer's sort.
    assert.deepEqual(net.built.sort, { field: 'amount', order, label: `Amount (${order === 'asc' ? 'ascending' : 'descending'})` }, order);
    assert.deepEqual(net.filters.at(-2), ['Sort by', net.built.sort.label]);
  }
  assert.deepEqual(invoiceDocument('gu', { sort: { field: 'net', order: 'desc' } }).built.sort.label, 'રકમ (ઉતરતા ક્રમમાં)');
  // It is an alias, not a column: no net column is printed, and other fields that are not columns still give the default order.
  assert.deepEqual(sortFields(invoicesRequest()), ['invoice_no', 'date', 'grn', 'amount', 'tax', 'status', 'net']);
  for (const field of ['net_total', 'constructor', '__proto__', 'hasownproperty']) {
    const fallback = invoiceDocument('en', { sort: { field, order: 'asc' } });
    assert.deepEqual(fallback.built.sort, { field: 'date', order: 'desc', label: 'Date (descending)' }, field);
    assert.deepEqual(invoiceNumbers(fallback.built), ['2026-0005', '2026-0004', '2026-0003', '2026-0002', '2026-0001'], field);
  }
  // The all-customers level lost its net column the same way: the app's net sort is an alias of its amount, and sorts by it.
  const customers = { success: true, data: { summary: { total_invoices: 6 }, by_customer: [
    { customer_name: 'Amar Traders', invoice_count: 3, total_amount: 323, latest_invoice_date: '2026-10-12' },
    { customer_name: 'Bharat Foods', invoice_count: 5, total_amount: 179, latest_invoice_date: '2026-10-08' },
    { customer_name: 'Chandra Stores', invoice_count: 1, total_amount: 250, latest_invoice_date: '2026-10-15' },
  ] } };
  const allBuilt = (fields, lang = 'en') => buildReport(parseReportRequest({ report: 'invoice-history', lang, ...invoicePeriod, ...fields }), unwrapReportBody(customers));
  const names = built => built.rows.map(row => row[0]);
  // By amount (179, 250, 323) is not the order by invoice count (1, 3, 5), by latest invoice (08, 12, 15 Oct) or by name.
  assert.deepEqual(names(allBuilt({})), ['Amar Traders', 'Chandra Stores', 'Bharat Foods']);
  for (const [order, expected] of [['asc', ['Bharat Foods', 'Chandra Stores', 'Amar Traders']], ['desc', ['Amar Traders', 'Chandra Stores', 'Bharat Foods']]]) {
    const net = allBuilt({ sort: { field: 'net', order } });
    assert.deepEqual(names(net), expected, order);
    assert.deepEqual(net.sort, { field: 'amount', order, label: `Amount (${order === 'asc' ? 'ascending' : 'descending'})` }, order);
    assert.deepEqual(allBuilt({ sort: { field: 'amount', order } }).rows, net.rows, order);
  }
  assert.deepEqual(allBuilt({ sort: { field: 'net', order: 'asc' } }, 'gu').sort.label, 'રકમ (ચઢતા ક્રમમાં)');
  assert.deepEqual(names(allBuilt({ sort: { field: 'invoices', order: 'asc' } })), ['Chandra Stores', 'Amar Traders', 'Bharat Foods'], 'its own columns still sort');
  assert.deepEqual(names(allBuilt({ sort: { field: 'latest', order: 'asc' } })), ['Bharat Foods', 'Amar Traders', 'Chandra Stores']);
  assert.deepEqual(allBuilt({ sort: { field: 'constructor', order: 'asc' } }).sort, { field: 'amount', order: 'desc', label: 'Amount (descending)' });
  assert.deepEqual(sortFields(parseReportRequest({ report: 'invoice-history', ...invoicePeriod })), ['customer', 'invoices', 'amount', 'latest', 'net']);
});

// ---------------------------------------------------------------------------
// Paid and Pending follow the money (migration 62), with or without the migration
// ---------------------------------------------------------------------------
// The owner's rule: "Paid is the money received and Pending is what is still owed. An invoice counts as Paid only when nothing
// is owed; a part-paid invoice stays Pending with the balance." Per invoice: received = the sum of its payments, never below 0
// and never above its total; balance = total - received; Paid when the balance is 0.50 or less (get_open_invoices_for_customer's
// tolerance: owed > 0.50 is open), otherwise Pending.
//
//   no    total  tax   payments (sum)            rule: status    received  balance
//   0101    14      1  14.00                      Paid            14.00      0.00   fully paid
//   0102    14      1   4.00                      Pending          4.00     10.00   part paid
//   0103   100      5  none                       Pending          0.00    100.00   unpaid
//   0104    50   2.50  60.00                      Paid            50.00      0.00   over-paid (60 of 50)
//   0105    20      1  19.50                      Paid            19.50      0.50   0.50 owed: within the tolerance
//   0106    20      1  19.49                      Pending         19.49      0.51   0.51 owed: just outside it
//   0107    30      3  status 'paid', no amount   Paid            30.00      0.00   "paid" without an amount: all of it
//   0108 125000  1250  1,00,000.50                Pending    1,00,000.50 24,999.50   Indian grouping in the row
// Together: amount 1,25,248.00 = Paid 1,00,137.49 + Pending 25,110.51.
const moneyCases = [
  // [number, day, total, tax, payment sum or null, rule status, received, balance]
  ['0101', '2026-01-16', 14, 1, 14, 'paid', 14, 0],
  ['0102', '2026-01-18', 14, 1, 4, 'pending', 4, 10],
  ['0103', '2026-01-20', 100, 5, null, 'pending', 0, 100],
  ['0104', '2026-01-22', 50, 2.5, 60, 'paid', 50, 0],
  ['0105', '2026-01-24', 20, 1, 19.5, 'paid', 19.5, 0.5],
  ['0106', '2026-01-26', 20, 1, 19.49, 'pending', 19.49, 0.51],
  ['0107', '2026-01-28', 30, 3, 'no amount', 'paid', 30, 0],
  ['0108', '2026-01-30', 125000, 1250, 100000.5, 'pending', 100000.5, 24999.5],
];
/**
 * The RPC's answer for those invoices. 'without' is a database with migration 61 only: payment_status.status is 'paid' as soon as
 * any payment row names the invoice, and its amount is the sum of the rows. 'with' is a database with migration 62: the status is
 * the rule's, and each invoice has the two new keys paid_amount and balance_amount. The summary is the RPC's own and the PDF must
 * not print it (in 'without' it counts the part-paid invoices as paid).
 */
const moneyAnswer = shape => ({ success: true, data: {
  summary: shape === 'with'
    ? { total_invoices: 8, total_amount: 125248, net_amount: 125248, paid_amount: 100137.49, pending_amount: 25110.51, paid_count: 4, pending_count: 4 }
    : { total_invoices: 8, total_amount: 125248, net_amount: 125248, paid_amount: 125148, pending_amount: 100, paid_count: 7, pending_count: 1 },
  invoices: [...moneyCases].reverse().map(([number, day, total, tax, sum, status, received, balance]) => {
    const rows = sum === null ? null : { paid_date: `${day}T06:00:00+00:00`, payment_ref: `UTR-${number}`, payment_mode: 'ONLINE', ...(sum === 'no amount' ? {} : { amount: sum }) };
    return {
      invoice_number: `2026-${number}`, invoice_date: `${day}T06:00:00+00:00`, grn_ref: `Z${number}`, total, tax_amount: tax, net_total: total,
      payment_status: sum === null ? { status: 'pending', paid_date: null, payment_ref: null }
        : { status: shape === 'with' ? status : 'paid', ...rows },
      ...(shape === 'with' ? { paid_amount: received, balance_amount: balance } : {}),
    };
  }) } });
const moneyShapes = { without: moneyAnswer('without'), with: moneyAnswer('with') };
const numbersOf = built => built.rows.map(row => row[0].slice(5));

test('Paid and Pending follow the money: fully paid, part paid, unpaid, over-paid, the 0.50 tolerance and "paid" without an amount', () => {
  for (const [shape, body] of Object.entries(moneyShapes)) {
    const en = invoiceDocument('en', {}, body).built;
    // Newest first. The status is the rule's, not the answer's: 0102, 0106 and 0108 are paid in part and are Pending in both shapes.
    assert.deepEqual(en.rows, [
      ['2026-0108', '30-01-2026', 'Z0108', '1,25,000.00', '1,250.00', 'Pending (Paid 1,00,000.50)'],
      ['2026-0107', '28-01-2026', 'Z0107', '30.00', '3.00', 'Paid'],
      ['2026-0106', '26-01-2026', 'Z0106', '20.00', '1.00', 'Pending (Paid 19.49)'],
      ['2026-0105', '24-01-2026', 'Z0105', '20.00', '1.00', 'Paid'],
      ['2026-0104', '22-01-2026', 'Z0104', '50.00', '2.50', 'Paid'],
      ['2026-0103', '20-01-2026', 'Z0103', '100.00', '5.00', 'Pending'],
      ['2026-0102', '18-01-2026', 'Z0102', '14.00', '1.00', 'Pending (Paid 4.00)'],
      ['2026-0101', '16-01-2026', 'Z0101', '14.00', '1.00', 'Paid'],
    ], shape);
    assert.deepEqual(en.totals, ['Total', '', '', '1,25,248.00', '1,264.50', ''], shape);
    // Paid = the money received (the over-payment counts 50, not 60), Pending = the balances; together the amount. The RPC's own
    // summary of the 'without' shape (Paid 1,25,148.00, Pending 100.00) is not what is printed.
    assert.deepEqual(en.summary, [['Invoices', '8'], ['Amount', '1,25,248.00'], ['Paid', '1,00,137.49'], ['Pending', '25,110.51']], shape);
    const gu = invoiceDocument('gu', {}, body).built;
    assert.deepEqual(gu.rows.map(row => row[5]), ['બાકી (ચૂકવેલ 1,00,000.50)', 'ચૂકવેલ', 'બાકી (ચૂકવેલ 19.49)', 'ચૂકવેલ', 'ચૂકવેલ', 'બાકી', 'બાકી (ચૂકવેલ 4.00)', 'ચૂકવેલ'], shape);
    assert.deepEqual(gu.summary, [['ઇન્વૉઇસ', '8'], ['રકમ', '1,25,248.00'], ['ચૂકવેલ', '1,00,137.49'], ['બાકી', '25,110.51']], shape);
    assert.deepEqual(gu.totals, ['કુલ', '', '', '1,25,248.00', '1,264.50', ''], shape);
    // The part payment is in the status cell of the printed document, and only there.
    const html = invoiceDocument('en', {}, body).html;
    assert.ok(html.includes('<td>Pending (Paid 4.00)</td>') && html.includes('<td>Pending (Paid 1,00,000.50)</td>') && html.includes('<td>Pending</td>'), shape);
    assert.ok(!html.includes('Paid 14.00') && !html.includes('Paid 50.00') && !html.includes('Paid 19.50') && !html.includes('Paid 30.00') && !html.includes('Paid 0.00'), `${shape}: no part payment on a paid or unpaid invoice`);
  }
  // Paid + Pending is the amount, in the whole document and under each choice (paise are exact).
  for (const lang of ['en', 'gu']) for (const status of [undefined, 'paid', 'pending']) {
    const { summary } = invoiceDocument(lang, { status }, moneyShapes.with).built;
    const [, amount, paid, pending] = summary.map(([, value]) => Math.round(Number(value.replaceAll(',', '')) * 100));
    assert.equal(paid + pending, amount, `${lang} ${status}`);
  }
});

test('the status choice follows the rule: a part-paid invoice is under Pending, an invoice owing 0.50 or less is under Paid', () => {
  for (const [shape, body] of Object.entries(moneyShapes)) {
    const paid = invoiceDocument('en', { status: 'paid' }, body);
    // Paid: 0107, 0105 (0.50 owed), 0104 (over-paid), 0101. Not 0102 (4.00 of 14.00), not 0106 (0.51 owed), not 0108.
    assert.deepEqual(numbersOf(paid.built), ['0107', '0105', '0104', '0101'], shape);
    assert.deepEqual(paid.built.rows.map(row => row[5]), ['Paid', 'Paid', 'Paid', 'Paid'], shape);
    assert.deepEqual(paid.built.totals, ['Total', '', '', '114.00', '7.50', ''], shape);
    // Paid here is the received money (113.50), and what 0105 still owes (0.50) is the Pending of this document.
    assert.deepEqual(paid.built.summary, [['Invoices', '4'], ['Amount', '114.00'], ['Paid', '113.50'], ['Pending', '0.50']], shape);
    assert.equal(paid.built.rowsTotal, 4);
    assert.deepEqual(paid.filters[2], ['Payment', 'Paid']);

    const pending = invoiceDocument('en', { status: 'pending' }, body);
    assert.deepEqual(numbersOf(pending.built), ['0108', '0106', '0103', '0102'], shape);
    assert.deepEqual(pending.built.rows.map(row => row[5]), ['Pending (Paid 1,00,000.50)', 'Pending (Paid 19.49)', 'Pending', 'Pending (Paid 4.00)'], shape);
    assert.deepEqual(pending.built.totals, ['Total', '', '', '1,25,134.00', '1,257.00', ''], shape);
    assert.deepEqual(pending.built.summary, [['Invoices', '4'], ['Amount', '1,25,134.00'], ['Paid', '1,00,023.99'], ['Pending', '25,110.01']], shape);
    assert.deepEqual(pending.filters[2], ['Payment', 'Pending']);
    // The two choices split the eight invoices, and their figures add up to the whole document's.
    assert.equal(numbersOf(paid.built).length + numbersOf(pending.built).length, 8);

    const guPaid = invoiceDocument('gu', { status: 'paid' }, body).built;
    const guPending = invoiceDocument('gu', { status: 'pending' }, body).built;
    assert.deepEqual(guPaid.summary, [['ઇન્વૉઇસ', '4'], ['રકમ', '114.00'], ['ચૂકવેલ', '113.50'], ['બાકી', '0.50']], shape);
    assert.deepEqual(guPending.summary, [['ઇન્વૉઇસ', '4'], ['રકમ', '1,25,134.00'], ['ચૂકવેલ', '1,00,023.99'], ['બાકી', '25,110.01']], shape);
    assert.deepEqual(guPending.rows.map(row => row[5]), ['બાકી (ચૂકવેલ 1,00,000.50)', 'બાકી (ચૂકવેલ 19.49)', 'બાકી', 'બાકી (ચૂકવેલ 4.00)'], shape);
  }
  // A sort by the status column orders by the rule's status (Paid before Pending), not by the answer's.
  const byStatus = invoiceDocument('en', { sort: { field: 'status', order: 'asc' } }, moneyShapes.without).built;
  assert.deepEqual(byStatus.rows.map(row => row[5].split(' ')[0]), ['Paid', 'Paid', 'Paid', 'Paid', 'Pending', 'Pending', 'Pending', 'Pending']);
});

test('the two keys of a newer answer, paid_amount and balance_amount, are not columns and are never printed', () => {
  assert.ok(!invoiceDocument('en', {}, moneyShapes.with).html.includes('balance_amount'));
  assert.deepEqual(sortFields(invoicesRequest()), ['invoice_no', 'date', 'grn', 'amount', 'tax', 'status', 'net']);
});

test('an amount that cannot be used: a paid invoice has received all of it, a pending one nothing, and money stays between 0 and the total', () => {
  const one = (total, payment_status, fields = {}) => ({ success: true, data: { summary: { total_invoices: 1 }, invoices: [
    { invoice_number: '2026-0900', invoice_date: '2026-01-05', grn_ref: 'Z', total, tax_amount: 0, net_total: total, payment_status }] } });
  const cell = (total, payment_status) => invoiceDocument('en', {}, one(total, payment_status)).built;
  // 'paid' with no amount, null, text or a non-number: the whole total is received. 'pending' with none: nothing.
  for (const amount of [undefined, null, '', 'abc', {}, [], NaN]) {
    assert.deepEqual(cell(14, { status: 'paid', amount }).rows[0].slice(3), ['14.00', '0.00', 'Paid'], `paid, amount ${String(amount)}`);
    assert.deepEqual(cell(14, { status: 'paid', amount }).summary.slice(2), [['Paid', '14.00'], ['Pending', '0.00']]);
    assert.deepEqual(cell(14, { status: 'pending', amount }).rows[0].slice(3), ['14.00', '0.00', 'Pending'], `pending, amount ${String(amount)}`);
    assert.deepEqual(cell(14, { status: 'pending', amount }).summary.slice(2), [['Paid', '0.00'], ['Pending', '14.00']]);
  }
  // A number sent as text is a number (numeric columns may come as text); a payment of 0 is nothing received; a negative sum is 0.
  assert.deepEqual(cell(14, { status: 'paid', amount: '4.00' }).rows[0][5], 'Pending (Paid 4.00)');
  assert.deepEqual(cell(14, { status: 'paid', amount: 0 }).rows[0][5], 'Pending');
  assert.deepEqual(cell(14, { status: 'paid', amount: 0 }).summary.slice(2), [['Paid', '0.00'], ['Pending', '14.00']]);
  assert.deepEqual(cell(14, { status: 'paid', amount: -5 }).summary.slice(2), [['Paid', '0.00'], ['Pending', '14.00']]);
  // Over-paid: received is the total, not the money paid.
  assert.deepEqual(cell(14, { status: 'paid', amount: 1000 }).summary.slice(1), [['Amount', '14.00'], ['Paid', '14.00'], ['Pending', '0.00']]);
  // The tolerance, to the paisa: 0.50 owed is Paid, 0.51 owed is Pending; a total with paise works the same way.
  assert.equal(cell(14, { status: 'paid', amount: 13.5 }).rows[0][5], 'Paid');
  assert.equal(cell(14, { status: 'paid', amount: 13.49 }).rows[0][5], 'Pending (Paid 13.49)');
  assert.equal(cell(0.5, { status: 'pending' }).rows[0][5], 'Paid', 'a total of 0.50 with nothing received owes 0.50: nothing is owed in the sense of the rule');
  assert.equal(cell(0.51, { status: 'pending' }).rows[0][5], 'Pending');
  assert.equal(cell(0, { status: 'pending' }).rows[0][5], 'Paid', 'an invoice of 0 owes nothing');
  assert.equal(cell(20.1, { status: 'paid', amount: 19.6 }).rows[0][5], 'Paid', '0.50 owed whatever the binary form of 20.1 - 19.6 is');
  // An invoice of another status word than paid or pending is worked out like any other (the app's rule): an amount that can be read is
  // the money received, whatever the word is, and with none nothing is received, so it is Pending for the whole total. It is never in neither sum.
  const odd = cell(14, { status: 'void', amount: 14 });
  assert.deepEqual(odd.rows[0].slice(3), ['14.00', '0.00', 'Paid']);
  assert.deepEqual(odd.summary.slice(1), [['Amount', '14.00'], ['Paid', '14.00'], ['Pending', '0.00']]);
  const unpaid = cell(14, { status: 'void' });
  assert.deepEqual(unpaid.rows[0].slice(3), ['14.00', '0.00', 'Pending']);
  assert.deepEqual(unpaid.summary.slice(1), [['Amount', '14.00'], ['Paid', '0.00'], ['Pending', '14.00']]);
  assert.deepEqual(invoiceDocument('en', {}, one(14, undefined)).built.rows[0].slice(3), ['14.00', '0.00', 'Pending']);
});

// ---------------------------------------------------------------------------
// Dates: a moment prints as the day it fell on in India, as the app's screen does
// ---------------------------------------------------------------------------
test('indiaDay keeps a plain day, moves a moment to India time, and gives nothing for anything else', () => {
  const cases = [
    // The edge of the day: 18:29:59 UTC is 23:59:59 in India, 18:30:00 UTC is midnight.
    ['2026-09-30T18:29:59Z', '2026-09-30'], ['2026-09-30T18:30:00Z', '2026-10-01'],
    ['2026-09-30T21:00:00+00:00', '2026-10-01'], ['2026-10-01T01:30:00+05:30', '2026-10-01'],
    // An offset behind UTC, and one that is written with no colon or with the hours only.
    ['2026-09-30T10:00:00-08:00', '2026-09-30'], ['2026-09-30T20:00:00-0800', '2026-10-01'], ['2026-09-30T21:00:00+00', '2026-10-01'],
    // The last day of a year, with no seconds, and with a fraction of a second.
    ['2025-12-31T21:00:00+00:00', '2026-01-01'], ['2025-12-31T21:00Z', '2026-01-01'], ['2026-09-30T21:00:00.123456+00:00', '2026-10-01'],
    // Postgres writes a space for the T and an offset of hours only.
    ['2026-09-30 21:00:00+00', '2026-10-01'], ['2026-09-30 18:29:59+00', '2026-09-30'], ['2026-09-30 21:00:00.5+00', '2026-10-01'],
    // A plain day is already a day.
    ['2026-10-01', '2026-10-01'], ['2026-01-31', '2026-01-31'],
    // Nothing to print: empty, null, not a date, a time that cannot be placed on a calendar (no offset), an impossible day or time.
    ['', ''], [null, ''], [undefined, ''], ['garbage', ''], [20260101, ''], ['2026-09-30T21:00:00', ''], ['2026-09-30 21:00:00', ''],
    ['2026-02-30T10:00:00Z', ''], ['2026-01-01T24:00:00Z', ''], ['2026-01-01T10:00:00+25:00', ''], ['2026-10-01 ', ''], ['01-10-2026', ''],
  ];
  const zone = process.env.TZ;
  try {
    // The result does not depend on the zone the function runs in.
    for (const tz of ['UTC', 'Asia/Kolkata', 'America/Los_Angeles', 'Pacific/Kiritimati']) {
      process.env.TZ = tz;
      for (const [value, expected] of cases) assert.equal(indiaDay(value), expected, `${tz}: ${JSON.stringify(value)}`);
    }
  } finally {
    if (zone === undefined) delete process.env.TZ; else process.env.TZ = zone;
  }
  // The cell is that day written DD-MM-YYYY, and empty when there is no day.
  assert.equal(formatCell('date', '2026-09-30T21:00:00+00:00', 'en'), '01-10-2026');
  assert.equal(formatCell('date', '2026-09-30T18:29:59Z', 'gu'), '30-09-2026');
  assert.equal(formatCell('date', '2026-09-30 21:00:00+00', 'en'), '01-10-2026');
  assert.equal(formatCell('date', '2026-10-01', 'en'), '01-10-2026');
  for (const value of [null, undefined, '', 'garbage', '2026-09-30T21:00:00']) assert.equal(formatCell('date', value, 'en'), '', String(value));
});

test('the date columns of the seven reports are the ones the document tests below cover, and no summary figure is a date', () => {
  const columns = [];
  for (const report of reportNames) {
    for (const level of ['customer', 'all']) {
      const definition = reportDefinitions[report][level];
      for (const column of definition.columns) if (column.kind === 'date' || column.kind === 'month') columns.push(`${report}/${level}/${column.key}:${column.kind}`);
      assert.deepEqual(definition.summary.filter(figure => figure.kind === 'date' || figure.kind === 'month'), [], `${report}/${level} summary`);
    }
  }
  assert.deepEqual(columns, [
    'grn-activity/customer/date:date', 'grn-activity/all/latest:date',
    'dispatch-activity/customer/date:date', 'dispatch-activity/all/latest:date',
    'invoice-history/customer/date:date', 'invoice-history/all/latest:date',
    'stock-summary/customer/date:date',
    'stock-aging/customer/date:date', 'stock-aging/customer/last_dispatch:date',
    'customer-activity/customer/month:month', 'customer-activity/all/last_activity:date',
  ]);
});

/** The document as the handler makes it, from an RPC answer, with the fixed clock. */
function documentOf(report, level, lang, body, extra = {}) {
  const period = periodReports.has(report) ? { from: '2026-01-01', to: '2026-02-28' } : {};
  const req = parseReportRequest({ report, lang, ...period, ...(level === 'customer' ? { customer_id: customer } : {}), ...extra });
  const built = buildReport(req, unwrapReportBody(body));
  const filters = reportFilters(req, level === 'customer' ? 'Amar Traders' : null, built, NOW);
  const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang, filters, summaryTitle: label(lang, 'summary'), summary: built.summary,
    columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
  return { built, html };
}
// 21:00 UTC is 02:30 the next morning in India: the last evening of a month is the first day of the next one.
const nightOfJanuary = '2026-01-31T21:00:00+00:00';
const nightOfFebruary = '2026-02-28T21:00:00+00:00';

test('a receipt made at 02:30 India time on 1 February prints as 1 February in the GRN activity and the stock aging PDFs, in both languages', () => {
  const grns = { success: true, data: { summary: { total_grns: 2, total_quantity: 20, total_invoiced_grns: 0 }, grns: [
    { gr_no: 'N0002', grn_date: nightOfJanuary, total_items: 1, total_qty: 10, items: [], dispatch_summary: { current_stock: 10 } },
    { gr_no: 'N0001', grn_date: '2026-01-31T18:00:00+00:00', total_items: 1, total_qty: 10, items: [], dispatch_summary: { current_stock: 10 } },
  ] } };
  const aging = { success: true, data: { summary: { total_quantity: 20 }, by_bucket: agingBuckets, items: [
    { item_name: 'Cumin', gr_no: 'N0002', grn_date: nightOfJanuary, rack: 'R1', current_stock: 10, aging_days: 3, dispatch_info: { last_dispatch_date: nightOfFebruary } },
    { item_name: 'Cumin', gr_no: 'N0001', grn_date: '2026-01-31T18:00:00+00:00', rack: 'R2', current_stock: 10, aging_days: 4, dispatch_info: { last_dispatch_date: '2026-02-28T18:29:59+00:00' } },
  ] } };
  for (const lang of ['en', 'gu']) {
    // 18:00 UTC is 23:30 on 31 January in India; 21:00 UTC is 1 February. Newest first by default.
    const grn = documentOf('grn-activity', 'customer', lang, grns);
    assert.deepEqual(grn.built.rows.map(row => [row[0], row[1]]), [['N0002', '01-02-2026'], ['N0001', '31-01-2026']], lang);
    assert.match(grn.html, /<td>N0002<\/td><td>01-02-2026<\/td>/, lang);
    assert.match(grn.html, /<td>N0001<\/td><td>31-01-2026<\/td>/, lang);
    // Both date columns of the aging report: the receipt, and the last dispatch (28 February 21:00 UTC is 1 March).
    const stock = documentOf('stock-aging', 'customer', lang, aging, { sort: { field: 'gr_no', order: 'desc' } });
    assert.deepEqual(stock.built.rows.map(row => [row[1], row[2], row[6]]), [['N0002', '01-02-2026', '01-03-2026'], ['N0001', '31-01-2026', '28-02-2026']], lang);
    assert.match(stock.html, /<td>N0002<\/td><td>01-02-2026<\/td><td>R1<\/td>/, lang);
    assert.match(stock.html, /<td>01-03-2026<\/td>/, lang);
  }
});

test('an invoice made at 02:30 India time on 1 February prints as 1 February in the invoice history, one customer and all customers, in both languages', () => {
  const invoices = { success: true, data: { summary: { total_invoices: 2 }, invoices: [
    { invoice_number: '2026-0002', invoice_date: nightOfJanuary, grn_ref: 'N0002', total: 200, tax_amount: 36, payment_status: { status: 'pending' } },
    { invoice_number: '2026-0001', invoice_date: '2026-01-31T18:00:00+00:00', grn_ref: 'N0001', total: 100, tax_amount: 18, payment_status: { status: 'paid' } },
  ] } };
  const customers = { success: true, data: { summary: { total_invoices: 2, total_customers: 2, total_amount: 300 }, by_customer: [
    { customer_name: 'Amar Traders', invoice_count: 1, total_amount: 200, latest_invoice_date: nightOfJanuary },
    { customer_name: 'Bharat Foods', invoice_count: 1, total_amount: 100, latest_invoice_date: '2026-01-31T18:00:00+00:00' },
  ] } };
  for (const lang of ['en', 'gu']) {
    const one = documentOf('invoice-history', 'customer', lang, invoices);
    assert.deepEqual(one.built.rows.map(row => [row[0], row[1]]), [['2026-0002', '01-02-2026'], ['2026-0001', '31-01-2026']], lang);
    assert.match(one.html, /<td>2026-0002<\/td><td>01-02-2026<\/td>/, lang);
    const all = documentOf('invoice-history', 'all', lang, customers);
    assert.deepEqual(all.built.rows.map(row => [row[0], row[3]]), [['Amar Traders', '01-02-2026'], ['Bharat Foods', '31-01-2026']], lang);
    assert.match(all.html, /<td class="num">200\.00<\/td><td>01-02-2026<\/td>/, lang);
  }
});

test('the last activity of a customer made at 02:30 India time on 1 February prints as 1 February in the all-customers customer activity, in both languages', () => {
  const customers = { success: true, data: { summary: { total_customers: 2 }, customers: [
    { customer_name: 'Amar Traders', customer_city: 'Unjha', current_stock: 20, total_grns: 1, total_dispatches: 0, total_invoice_amount: 0, last_activity_date: nightOfJanuary },
    { customer_name: 'Bharat Foods', customer_city: 'Unjha', current_stock: 10, total_grns: 1, total_dispatches: 0, total_invoice_amount: 0, last_activity_date: '2026-01-31T18:00:00+00:00' },
  ] } };
  for (const lang of ['en', 'gu']) {
    const { built, html } = documentOf('customer-activity', 'all', lang, customers);
    assert.deepEqual(built.rows.map(row => [row[0], row[6]]), [['Amar Traders', '01-02-2026'], ['Bharat Foods', '31-01-2026']], lang);
    assert.match(html, /<td class="num">0\.00<\/td><td>01-02-2026<\/td>/, lang);
  }
});

test('the days the database already gives as plain days print as they are, whatever the hour of a moment would have been', () => {
  // dispatch disp_date and latest_dispatch, the GRN activity's latest_grn, the stock summary's days (migrations 56 and 60) and the
  // activity detail's months are India days or months already: the last day of a month stays that day.
  const dispatch = { summary: { total_dispatches: 1 }, dispatches: [{ disp_no: 'I0001', disp_date: '2026-01-31', total_qty: 1, items: [] }] };
  const dispatchAll = { success: true, summary: {}, by_customer: [{ customer_name: 'Amar Traders', dispatch_count: 1, total_qty: 1, latest_dispatch: '2026-01-31' }] };
  const grnAll = { success: true, summary: {}, by_customer: [{ customer_name: 'Amar Traders', grn_count: 1, total_qty: 1, total_weight: 1, latest_grn: '2026-01-31' }] };
  const stock = { summary: {}, items: [{ item_name: 'Cumin', grns: [{ gr_no: 'N0001', date: '2026-01-31', package_mark: 'AT', rack: 'R1', stock: 1, item_weight: 1 }] }] };
  const months = { success: true, data: { summary: {}, monthly_trends: [{ month: '2026-01' }, { month: '2026-02' }] } };
  for (const lang of ['en', 'gu']) {
    assert.deepEqual(documentOf('dispatch-activity', 'customer', lang, dispatch).built.rows.map(row => row[1]), ['31-01-2026'], lang);
    assert.deepEqual(documentOf('dispatch-activity', 'all', lang, dispatchAll).built.rows.map(row => row[3]), ['31-01-2026'], lang);
    assert.deepEqual(documentOf('grn-activity', 'all', lang, grnAll).built.rows.map(row => row[3]), ['31-01-2026'], lang);
    assert.deepEqual(documentOf('stock-summary', 'customer', lang, stock).built.rows.map(row => row[2]), ['31-01-2026'], lang);
    assert.deepEqual(documentOf('customer-activity', 'customer', lang, months).built.rows.map(row => row[0]), ['01-2026', '02-2026'], lang);
  }
});

test('a sort by a date column orders by the India day that is printed, and by the true moment within a day', () => {
  const grns = dates => ({ success: true, data: { summary: {}, grns: dates.map(([gr_no, grn_date]) => ({ gr_no, grn_date, total_items: 1, total_qty: 1, items: [] })) } });
  const order = (dates, direction) => {
    const { built } = documentOf('grn-activity', 'customer', 'en', grns(dates), { sort: { field: 'date', order: direction } });
    return built.rows.map(row => `${row[0]} ${row[1]}`);
  };
  // 10:00 UTC and 20:00 UTC of 31 January are the same day in UTC but 31 January (15:30) and 1 February (01:30) in India; 05:00 UTC
  // on 1 February is 1 February (10:30) in India too, which is the same India day as the second.
  const dates = [['A', '2026-01-31T20:00:00+00:00'], ['B', '2026-01-31T10:00:00+00:00'], ['C', '2026-02-01T05:00:00+00:00']];
  assert.deepEqual(order(dates, 'asc'), ['B 31-01-2026', 'A 01-02-2026', 'C 01-02-2026']);
  assert.deepEqual(order(dates, 'desc'), ['C 01-02-2026', 'A 01-02-2026', 'B 31-01-2026']);
  // The same two days and the same UTC day, with one moment written in India's offset: 23:30 +05:30 is 18:00 UTC, which is
  // 31 January in India; 19:00 UTC is 1 February. The text "…T23:30…" sorts after "…T19:00…", the day does not.
  const mixed = [['M1', '2026-01-31T19:00:00+00:00'], ['M0', '2026-01-31T23:30:00+05:30']];
  assert.deepEqual(order(mixed, 'asc'), ['M0 31-01-2026', 'M1 01-02-2026']);
  assert.deepEqual(order(mixed, 'desc'), ['M1 01-02-2026', 'M0 31-01-2026']);
  // One India day, two moments written with different offsets: they keep their true order (19:00 UTC, then 22:00 UTC), which
  // is the reverse of their text ("2026-02-01T00:30+05:30" sorts after "2026-01-31T22:00+00:00").
  const sameDay = [['Q', '2026-01-31T22:00:00+00:00'], ['P', '2026-02-01T00:30:00+05:30']];
  assert.deepEqual(order(sameDay, 'asc'), ['P 01-02-2026', 'Q 01-02-2026']);
  assert.deepEqual(order(sameDay, 'desc'), ['Q 01-02-2026', 'P 01-02-2026']);
  // A date that is missing or cannot be read prints empty and comes last in either direction.
  const gaps = [['X', null], ['Y', '2026-01-31T10:00:00+00:00'], ['Z', 'garbage'], ['W', '2026-01-31T20:00:00+00:00']];
  assert.deepEqual(order(gaps, 'asc'), ['Y 31-01-2026', 'W 01-02-2026', 'X ', 'Z ']);
  assert.deepEqual(order(gaps, 'desc'), ['W 01-02-2026', 'Y 31-01-2026', 'X ', 'Z ']);
});

test('the time of the report is India\'s day and clock, so a report made at 02:30 on 1 October says 1 October', () => {
  const built = build('stock-summary', 'all', 'en');
  const stamp = (now, lang = 'en') => reportFilters(request({ lang }), null, built, now).at(-1);
  assert.deepEqual(stamp('2026-09-30T21:00:00.000Z'), ['', 'Last updated 01-10-2026 02:30 IST']);
  assert.deepEqual(stamp('2026-09-30T18:29:59.999Z'), ['', 'Last updated 30-09-2026 23:59 IST']);
  assert.deepEqual(stamp('2026-10-12T08:00:00.000Z'), ['', 'Last updated 12-10-2026 13:30 IST']);
  assert.deepEqual(stamp('2026-12-31T20:00:00.000Z', 'gu'), ['', 'છેલ્લે અપડેટ થયું: 01-01-2027 01:30 IST']);
});

// ---------------------------------------------------------------------------
// Review fixes of 2026-10-12: the item list's sorts, every status word, one row per invoice, the totals row of a cut table
// ---------------------------------------------------------------------------
// Packaging is not a sort of get_item_wise_stock_list (item_name, total_stock, total_qty, grn_count). The PDF used to sort the first
// 2,001 rows of the item-name order by packaging and print "Packaging (ascending)": a list of more than 2,001 items lost the item
// that is first by packaging. Now `packaging` is no sort of this report and gives the default, like any unknown field.
// Item order and packaging order differ here: by item Aniseed, Cumin, Fennel; by packaging Fennel (A bag), Cumin (M sack), Aniseed (Z container).
const packagingItems = { success: true, data: { total_count: 3, items: [
  { item_name: 'Aniseed', packaging: 'Z container', grn_count: 1, total_qty: 10, total_stock: 4 },
  { item_name: 'Cumin', packaging: 'M sack', grn_count: 2, total_qty: 30, total_stock: 9 },
  { item_name: 'Fennel', packaging: 'A bag', grn_count: 3, total_qty: 20, total_stock: 1 },
] } };

test('the item stock summary has four sorts, the ones the server does; packaging is not one and gives the default, item ascending', () => {
  const defaults = { p_search_query: null, p_limit: maxReportRows + 1, p_offset: 0, p_sort_by: 'item_name', p_sort_order: 'asc' };
  for (const level of ['customer', 'all']) for (const order of ['asc', 'desc']) for (const lang of ['en', 'gu']) {
    const req = parseReportRequest({ report: 'item-stock-summary', lang, ...(level === 'customer' ? { customer_id: customer } : {}), sort: { field: 'packaging', order } });
    const where = `${level} ${order} ${lang}`;
    assert.deepEqual(reportLevel(req).rpc(req).args, { p_customer_id: level === 'customer' ? customer : null, ...defaults }, where);
    const built = buildReport(req, unwrapReportBody(packagingItems));
    assert.deepEqual(built.sort, { field: 'item', order: 'asc', label: lang === 'en' ? 'Item (ascending)' : 'આઇટમ (ચઢતા ક્રમમાં)' }, where);
    assert.deepEqual(built.rows.map(row => row[0]), ['Aniseed', 'Cumin', 'Fennel'], where);
    // Exactly the four sorts of the database function, in the order of the columns.
    assert.deepEqual(sortFields(req), ['item', 'grns', 'received', 'stock'], where);
  }
  // The four sorts still work and still ask the server: stock descending is total_stock desc and the table is in that order.
  const byStock = parseReportRequest({ report: 'item-stock-summary', sort: { field: 'stock', order: 'desc' } });
  assert.equal(reportLevel(byStock).rpc(byStock).args.p_sort_by, 'total_stock');
  const built = buildReport(byStock, unwrapReportBody(packagingItems));
  assert.deepEqual([built.sort.field, built.sort.label, built.rows.map(row => row[0])], ['stock', 'Stock (descending)', ['Cumin', 'Aniseed', 'Fennel']]);
  // The reported case: 2,002 items, the first 2,001 (by name) in "Z container", the last in "A container". The RPC sends 2,001 rows.
  const prefix = { success: true, data: { total_count: 2002, items: Array.from({ length: maxReportRows + 1 }, (_, index) => (
    { item_name: `Fictional ${String(index).padStart(4, '0')}`, packaging: 'Z container', grn_count: 1, total_qty: 1, total_stock: 1 })) } };
  const request2002 = parseReportRequest({ report: 'item-stock-summary', sort: { field: 'packaging', order: 'asc' } });
  const cut = buildReport(request2002, unwrapReportBody(prefix));
  assert.deepEqual([cut.sort.label, cut.rows.length, cut.rows[0][0], cut.rowsTotal, cut.truncated], ['Item (ascending)', maxReportRows, 'Fictional 0000', 2002, true]);
  // Other reports keep every sort they had: all their columns (and the aliases of the invoice history).
  for (const report of reportNames.filter(name => name !== 'item-stock-summary')) for (const level of ['customer', 'all']) {
    const req = parseReportRequest({ report, ...(level === 'customer' ? { customer_id: customer } : {}), ...(periodReports.has(report) ? invoicePeriod : {}) });
    const definition = reportLevel(req);
    assert.deepEqual(sortFields(req), [...definition.columns.map(column => column.key), ...Object.keys(definition.sortAliases ?? {})], `${report} ${level}`);
  }
});

// The money rule as it was before this fix, for an invoice of 0 or more with the word paid or pending: the PDF must still print it.
const usableAmount = value => (typeof value === 'number' && Number.isFinite(value)) || (typeof value === 'string' && value.trim() !== '' && Number.isFinite(Number(value)))
  ? Number(value) : null;
const wasMoney = (word, total, amount) => {
  const totalPaise = Math.round(total * 100);
  const usable = usableAmount(amount);
  const money = usable === null ? (word === 'paid' ? totalPaise : 0) : Math.round(usable * 100);
  const received = Math.max(0, Math.min(money, totalPaise));
  const balance = totalPaise - received;
  return { status: balance <= 50 ? 'paid' : 'pending', received, balance };
};
// The app's rule (rn-warehouse-template src/features/filters/configs/reports/invoicePayment.ts, invoicePayment()), for any word and any total.
const appMoney = (word, total, amount) => {
  const totalPaise = Math.round((Number(total) || 0) * 100);
  const usable = usableAmount(amount);
  const recorded = usable === null ? (word === 'paid' ? totalPaise : 0) : Math.round(usable * 100);
  const balance = Math.max(totalPaise - Math.max(recorded, 0), 0);
  return { status: balance <= 50 ? 'paid' : 'pending', received: totalPaise - balance, balance };
};
const oneInvoice = (total, payment_status) => ({ success: true, data: { summary: { total_invoices: 1 }, invoices: [
  { invoice_number: '2026-0900', invoice_date: '2026-01-05', grn_ref: 'Z', total, tax_amount: 0, net_total: total, ...(payment_status === undefined ? {} : { payment_status }) }] } });
const paiseOf = text => Math.round(Number(text.replaceAll(',', '')) * 100);
/** What the PDF prints for the one invoice: its status word as printed, and the received and balance as the summary adds them up. */
function printedMoney(total, payment_status) {
  const { rows, summary } = invoiceDocument('en', {}, oneInvoice(total, payment_status)).built;
  return { status: rows[0][5].split(' ')[0].toLowerCase(), received: paiseOf(summary[2][1]), balance: paiseOf(summary[3][1]), amount: paiseOf(summary[1][1]) };
}

test('an invoice of 0 or more with the word paid or pending is worked out exactly as before', () => {
  let compared = 0;
  for (const total of [0, 0.5, 0.51, 14, 100.1, 125000]) {
    for (const amount of [undefined, null, '', 'abc', -5, 0, 0.25, 4, '4.00', 13.5, 13.49, 14, 99.95, 1000]) {
      for (const word of ['paid', 'pending']) {
        const expected = wasMoney(word, total, amount);
        assert.deepEqual(printedMoney(total, { status: word, amount }), { ...expected, amount: Math.round(total * 100) }, `${word} ${total} ${String(amount)}`);
        compared += 1;
      }
    }
  }
  assert.equal(compared, 168);
});

test('any status word is worked out by the app\'s rule: no payment is Pending for the whole total, Paid + Pending = Amount, and the invoice is under one choice', () => {
  const words = ['paid', 'pending', 'void', 'cancelled', 'PAID', '', null, undefined, 5, {}];
  for (const total of [-4, 0, 0.5, 14, 89]) {
    for (const amount of [undefined, null, 'abc', -5, 0, 4, 13.5, 14, 90]) {
      for (const word of words) {
        const expected = appMoney(word, total, amount);
        const printed = printedMoney(total, { status: word, amount });
        assert.deepEqual(printed, { ...expected, amount: Math.round(total * 100) }, `${String(word)} ${total} ${String(amount)}`);
        assert.equal(printed.received + printed.balance, printed.amount, `${String(word)} ${total} ${String(amount)}: Paid + Pending = Amount`);
      }
    }
  }
  // The worked example: 89.00, a word of no meaning and no payment: Pending for 89.00 (it was in the amount only).
  const void89 = invoiceDocument('en', {}, oneInvoice(89, { status: 'void' })).built;
  assert.deepEqual(void89.rows[0].slice(3), ['89.00', '0.00', 'Pending']);
  assert.deepEqual(void89.summary.slice(1), [['Amount', '89.00'], ['Paid', '0.00'], ['Pending', '89.00']]);
  // No payment_status at all, and one that is not an object, are the same: Pending for the whole total.
  for (const status of [undefined, null, 'paid', 7]) {
    assert.deepEqual(invoiceDocument('en', {}, oneInvoice(89, status)).built.summary.slice(1), [['Amount', '89.00'], ['Paid', '0.00'], ['Pending', '89.00']], String(status));
  }
  // A credit (less than 0, which the database does not allow) owes nothing: received is its total, Paid.
  assert.deepEqual(invoiceDocument('en', {}, oneInvoice(-4, { status: 'pending' })).built.summary.slice(1), [['Amount', '-4.00'], ['Paid', '-4.00'], ['Pending', '0.00']]);
  // Under the choices each invoice is listed once: the two choices together are the whole document.
  const mixed = { success: true, data: { summary: { total_invoices: 4 }, invoices: [
    { invoice_number: 'A', invoice_date: '2026-01-04', grn_ref: 'Z', total: 10, tax_amount: 0, payment_status: { status: 'paid', amount: 10 } },
    { invoice_number: 'B', invoice_date: '2026-01-03', grn_ref: 'Z', total: 10, tax_amount: 0, payment_status: { status: 'void' } },
    { invoice_number: 'C', invoice_date: '2026-01-02', grn_ref: 'Z', total: 10, tax_amount: 0, payment_status: { status: 'cancelled', amount: 10 } },
    { invoice_number: 'D', invoice_date: '2026-01-01', grn_ref: 'Z', total: 10, tax_amount: 0 },
  ] } };
  assert.deepEqual(invoiceNumbers(invoiceDocument('en', { status: 'paid' }, mixed).built), ['A', 'C']);
  assert.deepEqual(invoiceNumbers(invoiceDocument('en', { status: 'pending' }, mixed).built), ['B', 'D']);
  assert.deepEqual(invoiceDocument('en', {}, mixed).built.summary, [['Invoices', '4'], ['Amount', '40.00'], ['Paid', '20.00'], ['Pending', '20.00']]);
});

test('an invoice history without a choice prints the RPC\'s own count, whatever the number of rows listed', () => {
  const counted = { success: true, data: { summary: { total_invoices: 9 }, invoices: mixedInvoices.data.invoices } };
  assert.equal(invoiceDocument('en', {}, counted).built.summary[0][1], '9');
});

// The totals row of a table that was cut at the limit adds up the printed rows only, while the summary covers the whole report.
function cutDocument(req, body) {
  const built = buildReport(req, unwrapReportBody(body));
  const lang = req.lang;
  const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang, filters: reportFilters(req, null, built, NOW), summaryTitle: label(lang, 'summary'),
    summary: built.summary, columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
  return { built, html };
}
const agingItems = count => ({ success: true, data: { summary: { total_quantity: 1 }, items: Array.from({ length: count }, (_, index) => ({
  item_name: `Item ${index}`, gr_no: `Z${index}`, grn_date: '2026-01-01', rack: 'R', current_stock: 1, aging_days: index })) } });
const itemList = (rows, total) => ({ success: true, data: { total_count: total, items: Array.from({ length: rows }, (_, index) => ({ item_name: `I${index}`, total_stock: 1 })) } });
const invoiceList = (paid, pending) => ({ success: true, data: { summary: { total_invoices: paid + pending }, invoices: [
  ...Array.from({ length: paid }, (_, index) => ({ invoice_number: `P${index}`, invoice_date: '2026-01-05', grn_ref: 'Z', total: 1, tax_amount: 0, payment_status: { status: 'paid', amount: 1 } })),
  ...Array.from({ length: pending }, (_, index) => ({ invoice_number: `Q${index}`, invoice_date: '2026-01-06', grn_ref: 'Z', total: 1, tax_amount: 0, payment_status: { status: 'pending' } })),
] } });

test('the totals row of a table cut at the limit says "Total of rows shown"; a table that was not cut says "Total", in both languages', () => {
  const words = { en: ['Total', 'Total of rows shown'], gu: ['કુલ', 'દેખાતી લાઇનનો કુલ'] };
  const cases = [
    // [name, request fields, cut answer, answer exactly at the limit, answer one past the limit]
    ['stock-aging, one customer', { report: 'stock-aging', customer_id: customer }, agingItems(2500), agingItems(maxReportRows), agingItems(maxReportRows + 1)],
    ['item stock summary, read one row past the limit', { report: 'item-stock-summary' }, itemList(maxReportRows + 1, 3100), itemList(maxReportRows, maxReportRows), itemList(maxReportRows + 1, maxReportRows + 1)],
    ['invoice history under a choice', { report: 'invoice-history', customer_id: customer, status: 'paid', ...invoicePeriod }, invoiceList(2100, 100), invoiceList(maxReportRows, 100), invoiceList(maxReportRows + 1, 0)],
  ];
  for (const lang of ['en', 'gu']) {
    const [plain, shown] = words[lang];
    for (const [name, fields, cut, exact, past] of cases) {
      const req = parseReportRequest({ ...fields, lang });
      const long = cutDocument(req, cut);
      assert.equal(long.built.truncated, true, `${name} ${lang}`);
      assert.equal(long.built.rows.length, maxReportRows);
      assert.equal(long.built.totals[0], shown, `${name} ${lang}: cut`);
      assert.ok(long.html.includes(`<tr class="totals"><td>${shown}</td>`), `${name} ${lang}: cut, in the document`);
      assert.ok(!long.html.includes(`<tr class="totals"><td>${plain}</td>`), `${name} ${lang}: cut, no plain Total row`);
      const whole = cutDocument(req, exact);
      assert.equal(whole.built.truncated, false, `${name} ${lang} at the limit`);
      assert.equal(whole.built.totals[0], plain, `${name} ${lang} at the limit`);
      assert.ok(whole.html.includes(`<tr class="totals"><td>${plain}</td>`), `${name} ${lang} at the limit: in the document`);
      assert.ok(!whole.html.includes(shown), `${name} ${lang} at the limit: no "${shown}"`);
      // One row past the limit is cut again (the item list is read one row past it and knows it is cut by its count).
      const over = cutDocument(req, past);
      assert.equal(over.built.truncated, true, `${name} ${lang} one past`);
      assert.equal(over.built.totals[0], shown, `${name} ${lang} one past`);
    }
  }
  assert.deepEqual([label('en', 'totalShown'), label('gu', 'totalShown')], ['Total of rows shown', 'દેખાતી લાઇનનો કુલ']);
  // The summary above still covers the whole report while the totals row adds up the rows printed.
  const aging = cutDocument(parseReportRequest({ report: 'stock-aging', customer_id: customer }), agingItems(2500)).built;
  assert.equal(aging.totals[4], '2,000');
  const invoices = cutDocument(parseReportRequest({ report: 'invoice-history', customer_id: customer, status: 'paid', ...invoicePeriod }), invoiceList(2100, 100)).built;
  assert.deepEqual([invoices.totals.slice(0, 4), invoices.summary.slice(0, 2)], [['Total of rows shown', '', '', '2,000.00'], [['Invoices', '2,100'], ['Amount', '2,100.00']]]);
});

test('the GRN activity PDF reads invoice_number of invoice_status', () => {
  const grn = (invoice_status) => ({ success: true, data: { summary: { total_grns: 1, total_quantity: 1, total_invoiced_grns: 1 }, grns: [
    { gr_no: 'Z0001', grn_date: '2026-01-20', total_items: 1, total_qty: 1, items: [{ weight: 10, quantity: 1 }], dispatch_summary: { current_stock: 1 }, invoice_status }] } });
  const req = parseReportRequest({ report: 'grn-activity', customer_id: customer, ...invoicePeriod });
  assert.equal(buildReport(req, unwrapReportBody(grn({ is_invoiced: true, invoice_id: 'x', invoice_number: '2026-7101', invoice_count: 2 }))).rows[0][5], '2026-7101');
  assert.equal(buildReport(req, unwrapReportBody(grn({ is_invoiced: false, invoice_id: null, invoice_number: null, invoice_count: 0 }))).rows[0][5], '');
});

// ---------------------------------------------------------------------------
// invoicing, bucket and search: the app's other choices of a report screen (SR-03 of the 2026-10-13 review)
// ---------------------------------------------------------------------------
// The app's Invoiced / Not invoiced choice (GRN activity of one customer), its age bucket (stock aging of one customer) and
// its item search (item stock summary). The first two drop rows after the RPC answered and work the summary out from the
// rows listed, as status does; the search goes to the item RPC. Without them a PDF is what it was (the byte-for-byte test).
const grnRequest = (fields = {}) => parseReportRequest({ report: 'grn-activity', customer_id: customer, ...invoicePeriod, ...fields });
const agingRequest = (fields = {}) => parseReportRequest({ report: 'stock-aging', customer_id: customer, ...fields });
const itemRequest = (fields = {}) => parseReportRequest({ report: 'item-stock-summary', ...fields });
const otherReports = name => reportNames.filter(report => report !== name);
const periodOf = report => periodReports.has(report) ? invoicePeriod : {};

test('invoicing, bucket and search are accepted where the app has them, and null or a blank search is no choice', () => {
  for (const invoicing of ['invoiced', 'not_invoiced', 'partly_invoiced']) assert.equal(grnRequest({ invoicing }).invoicing, invoicing);
  for (const bucket of ['0-120', '121-240', '241-364', 'over-364']) assert.equal(agingRequest({ bucket }).bucket, bucket);
  for (const fields of [{}, { invoicing: null }, { invoicing: undefined }]) assert.equal(grnRequest(fields).invoicing, null);
  for (const fields of [{}, { bucket: null }, { bucket: undefined }]) assert.equal(agingRequest(fields).bucket, null);
  // null is the same as leaving a choice out, on every report.
  for (const report of reportNames) {
    const base = { report, ...periodOf(report) };
    assert.deepEqual(parseReportRequest({ ...base, invoicing: null, bucket: null, search: null }), parseReportRequest(base), report);
  }
  // The search is trimmed; a blank one is none; it is taken at both levels of the item stock summary.
  assert.equal(itemRequest({ search: '  cumin seeds  ' }).search, 'cumin seeds');
  assert.equal(itemRequest({ customer_id: customer, search: 'Z0010' }).search, 'Z0010');
  for (const search of ['', '   ', ' ', null, undefined]) assert.equal(itemRequest({ search }).search, null, JSON.stringify(search));
  assert.equal(itemRequest({ search: 'a'.repeat(maxSearchLength) }).search.length, 80);
  assert.equal(itemRequest({ search: ` ${'a'.repeat(maxSearchLength)}  ` }).search.length, 80, 'the limit is on the trimmed text');
  // Gujarati with its vowel signs and joiners, and an emoji (a surrogate pair), are text.
  for (const search of ['જીરું', 'ક્‍ષ', 'વરિયાળી 50', 'cumin \u{1F33F}']) assert.equal(itemRequest({ search }).search, search);
  assert.equal(maxSearchLength, 80);
  assert.deepEqual(grnRequest({ invoicing: 'not_invoiced', lang: 'gu', sort: { field: 'quantity', order: 'asc' } }), {
    report: 'grn-activity', customerId: customer, from: '2026-01-01', to: '2026-01-31', sort: { field: 'quantity', order: 'asc' }, lang: 'gu',
    status: null, invoicing: 'not_invoiced', bucket: null, search: null,
  });
});

test('invoicing, bucket and search are refused on another report, without the customer, or with a value the app does not send, and never echoed', () => {
  const invoicingScope = 'invoicing is only for the GRN activity of one customer';
  const invoicingValue = "invoicing must be 'invoiced', 'not_invoiced' or 'partly_invoiced'";
  const bucketScope = 'bucket is only for the stock aging of one customer';
  const bucketValue = "bucket must be '0-120', '121-240', '241-364' or 'over-364'";
  const searchScope = 'search is only for the item stock summary';
  const searchText = 'search must be text without control characters';
  const searchLength = 'search must not be longer than 80 characters';
  for (const invoicing of ['invoiced', 'not_invoiced', 'all']) {
    rejects({ report: 'grn-activity', ...invoicePeriod, invoicing }, invoicingScope);
    for (const report of otherReports('grn-activity')) {
      rejects({ report, ...periodOf(report), invoicing }, invoicingScope);
      rejects({ report, customer_id: customer, ...periodOf(report), invoicing }, invoicingScope);
    }
  }
  for (const invoicing of ['', 'all', 'Invoiced', 'INVOICED', 'not-invoiced', 'notInvoiced', ' invoiced', 0, true, {}, ['invoiced']]) {
    rejects({ report: 'grn-activity', customer_id: customer, ...invoicePeriod, invoicing }, invoicingValue);
  }
  for (const bucket of ['0-120', 'over-364']) {
    rejects({ report: 'stock-aging', bucket }, bucketScope);
    for (const report of otherReports('stock-aging')) {
      rejects({ report, ...periodOf(report), bucket }, bucketScope);
      rejects({ report, customer_id: customer, ...periodOf(report), bucket }, bucketScope);
    }
  }
  // The RPC's key '364+' is not the app's id; nor is any other spelling.
  for (const bucket of ['364+', 'over364', 'Over-364', '0-121', '0–120', 'all', '', 120, true, {}, ['0-120']]) {
    rejects({ report: 'stock-aging', customer_id: customer, bucket }, bucketValue);
  }
  for (const search of ['cumin', '', '  ']) {
    for (const report of otherReports('item-stock-summary')) {
      rejects({ report, ...periodOf(report), search }, searchScope);
      rejects({ report, customer_id: customer, ...periodOf(report), search }, searchScope);
    }
  }
  for (const search of [5, 0, true, false, {}, ['cumin'], { text: 'cumin' }]) rejects({ report: 'item-stock-summary', search }, searchText);
  for (const search of ['cu\u0000min', 'cu\nmin', 'cumin\t', '\u0007', 'a\u007fb', 'a\u0085b', 'a\u009fb', 'lone \ud800', '\udc00']) {
    rejects({ report: 'item-stock-summary', search }, searchText);
  }
  for (const search of ['a'.repeat(81), `${'જ'.repeat(81)}`, ` ${'a'.repeat(81)} `]) rejects({ report: 'item-stock-summary', search }, searchLength);
  // A refusal is its fixed message and nothing else.
  const secret = 'secret-value-4711';
  for (const [body, message] of [
    [{ report: 'grn-activity', customer_id: customer, ...invoicePeriod, invoicing: secret }, invoicingValue],
    [{ report: 'stock-summary', invoicing: secret }, invoicingScope],
    [{ report: 'stock-aging', customer_id: customer, bucket: secret }, bucketValue],
    [{ report: 'stock-summary', bucket: secret }, bucketScope],
    [{ report: 'stock-summary', search: secret }, searchScope],
    [{ report: 'item-stock-summary', search: `${secret}\u0000` }, searchText],
    [{ report: 'item-stock-summary', search: secret.repeat(9) }, searchLength],
  ]) {
    assert.throws(() => parseReportRequest(body), error => {
      assert.deepEqual(error, { status: 400, message });
      assert.ok(!JSON.stringify(error).includes(secret));
      return true;
    });
  }
});

// One customer's GRNs: two invoiced, one not invoiced, and one whose answer has no invoice_status (not invoiced, as in the app).
// The RPC's summary covers all four, so a figure taken from it would show.
const grnMix = { success: true, data: { summary: { total_grns: 4, total_quantity: 155, total_invoiced_grns: 2 }, grns: [
  { gr_no: 'Z0001', grn_date: '2026-01-05', total_items: 1, total_qty: 100, items: [{ quantity: 100, weight: 50 }], dispatch_summary: { current_stock: 60 },
    invoice_status: { is_invoiced: true, invoice_id: 'i1', invoice_number: '2026-1' } },
  { gr_no: 'Z0002', grn_date: '2026-01-12', total_items: 1, total_qty: 40, items: [{ quantity: 40, weight: 25 }], dispatch_summary: { current_stock: 40 },
    invoice_status: { is_invoiced: false, invoice_id: null, invoice_number: null } },
  { gr_no: 'Z0003', grn_date: '2026-01-20', total_items: 2, total_qty: 10, items: [{ quantity: 6, weight: 30 }, { quantity: 4, weight: 30 }],
    dispatch_summary: { current_stock: 0 }, invoice_status: { is_invoiced: true, invoice_id: 'i2', invoice_number: '2026-2' } },
  { gr_no: 'Z0004', grn_date: '2026-01-25', total_items: 1, total_qty: 5, items: [{ quantity: 5, weight: 20 }], dispatch_summary: { current_stock: 5 } },
] } };

function documentWith(req, answer, customerName = 'Amar Traders') {
  const built = buildReport(req, unwrapReportBody(answer));
  const filters = reportFilters(req, customerName, built, NOW);
  const html = reportHtml({ title: built.title, company: 'Fictional Cold Storage', lang: req.lang, filters, summaryTitle: label(req.lang, 'summary'),
    summary: built.summary, columns: built.columns, rows: built.rows, totals: built.totals, note: '', empty: built.empty });
  return { built, filters, html };
}

test('with invoicing only the GRNs of that choice are listed, and the summary is worked out from them, in English and Gujarati', () => {
  const cases = {
    not_invoiced: { numbers: ['Z0004', 'Z0002'], totals: ['', '2', '45', '45', ''],
      en: [['GRNs', '2'], ['Quantity', '45'], ['Invoiced', '0']], word: ['Not invoiced', 'ઇન્વૉઇસ બાકી'] },
    invoiced: { numbers: ['Z0003', 'Z0001'], totals: ['', '3', '110', '60', ''],
      en: [['GRNs', '2'], ['Quantity', '110'], ['Invoiced', '2']], word: ['Invoiced', 'ઇન્વૉઇસ બન્યું'] },
  };
  for (const [invoicing, expected] of Object.entries(cases)) {
    const en = documentWith(grnRequest({ invoicing }), grnMix);
    assert.deepEqual(en.built.rows.map(row => row[0]), expected.numbers, invoicing);
    assert.deepEqual(en.built.totals, ['Total', ...expected.totals], invoicing);
    assert.deepEqual(en.built.summary, expected.en, invoicing);
    assert.equal(en.built.rowsTotal, 2);
    assert.deepEqual(en.filters, [['Customer', 'Amar Traders'], ['Period', '01-01-2026 – 31-01-2026'], ['Invoicing', expected.word[0]],
      ['Sort by', 'Date (descending)'], ['', 'Last updated 12-10-2026 13:30 IST']]);
    assert.equal(en.html.split(`<span class="filter"><strong>Invoicing:</strong> ${expected.word[0]}</span>`).length - 1, 2, 'under the title and in the table header');
    for (const number of ['Z0001', 'Z0002', 'Z0003', 'Z0004'].filter(number => !expected.numbers.includes(number))) assert.ok(!en.html.includes(number), number);

    const gu = documentWith(grnRequest({ invoicing, lang: 'gu' }), grnMix);
    assert.deepEqual(gu.built.rows, en.built.rows);
    assert.deepEqual(gu.built.summary, [['આવક પાવતી', expected.en[0][1]], ['નંગ', expected.en[1][1]], ['ઇન્વૉઇસ બન્યું', expected.en[2][1]]]);
    assert.deepEqual(gu.filters[2], ['ઇન્વૉઇસ', expected.word[1]]);
    assert.equal(gu.html.split(`<span class="filter"><strong>ઇન્વૉઇસ:</strong> ${expected.word[1]}</span>`).length - 1, 2);
  }
  // Without the choice: every GRN, the RPC's own figures (the figures are the RPC's own, none of them a weight), and no invoicing line.
  for (const fields of [{}, { invoicing: null }]) {
    const all = documentWith(grnRequest(fields), grnMix);
    assert.deepEqual(all.built.rows.map(row => row[0]), ['Z0004', 'Z0003', 'Z0002', 'Z0001']);
    assert.deepEqual(all.built.summary, [['GRNs', '4'], ['Quantity', '155'], ['Invoiced', '2']]);
    assert.ok(!all.filters.some(([key]) => key === 'Invoicing'));
    assert.ok(!all.html.includes('Invoicing'));
  }
  // A choice that lists nothing: the empty text, no totals row, and zeros, not the RPC's figures.
  const none = documentWith(grnRequest({ invoicing: 'invoiced' }), fixtures['grn-activity'].customer);
  assert.deepEqual([none.built.rows, none.built.totals, none.built.empty], [[], null, 'No GRNs in this period']);
  assert.deepEqual(none.built.summary, [['GRNs', '0'], ['Quantity', '0'], ['Invoiced', '0']]);
  // The choice works with a sort, and the RPC is asked exactly as without it.
  assert.deepEqual(documentWith(grnRequest({ invoicing: 'not_invoiced', sort: { field: 'quantity', order: 'desc' } }), grnMix).built.rows.map(row => row[0]), ['Z0002', 'Z0004']);
  assert.deepEqual(reportLevel(grnRequest({ invoicing: 'invoiced' })).rpc(grnRequest({ invoicing: 'invoiced' })), reportLevel(grnRequest()).rpc(grnRequest()));
});

test('a stock line is in the bucket the RPC names, or else in the one its age falls in, as in the app', () => {
  const cases = [
    [{ aging_days: 0 }, '0-120'], [{ aging_days: 120 }, '0-120'], [{ aging_days: 121 }, '121-240'], [{ aging_days: 240 }, '121-240'],
    [{ aging_days: 241 }, '241-364'], [{ aging_days: 364 }, '241-364'], [{ aging_days: 365 }, 'over-364'], [{ aging_days: '130' }, '121-240'],
    // The RPC's keys: '364+' is the app's 'over-364'; a named bucket wins over the days, as in the app's lineBucket.
    [{ aging_bucket: '0-120', aging_days: 500 }, '0-120'], [{ aging_bucket: '121-240' }, '121-240'], [{ aging_bucket: '241-364' }, '241-364'],
    [{ aging_bucket: '364+', aging_days: 10 }, 'over-364'],
    // A key the default buckets do not make, or an inherited name, falls back to the days.
    [{ aging_bucket: 'over-364', aging_days: 10 }, '0-120'], [{ aging_bucket: '0-90', aging_days: 200 }, '121-240'],
    [{ aging_bucket: 'constructor', aging_days: 400 }, 'over-364'], [{ aging_bucket: '__proto__', aging_days: 250 }, '241-364'],
    [{}, null], [{ aging_bucket: null, aging_days: null }, null], [{ aging_days: 'old' }, null],
  ];
  for (const [line, bucket] of cases) assert.equal(stockLineBucket(line), bucket, JSON.stringify(line));
});

// One customer's stock lines: the RPC names the bucket of some and not of others. Its summary and by_bucket cover all eight
// lines (units 128, average 196, 3 lines over 364 days), which no bucket choice lists, so a figure taken from it would show.
const agingMix = { success: true, data: { summary: { total_quantity: 128, average_age_days: 196, qty_over_365_days: 50 },
  by_bucket: { ...oldestBuckets, '364+': { item_count: 3, total_quantity: 57, percentage: 45 } }, items: [
    { item_name: 'Cumin', gr_no: 'Z0001', grn_date: '2025-01-01', rack: 'R1', current_stock: 30, aging_days: 400, aging_bucket: '364+' },
    { item_name: 'Cumin', gr_no: 'Z0002', grn_date: '2025-01-31', rack: 'R1', current_stock: 20, aging_days: 370 },
    { item_name: 'Cumin', gr_no: 'Z0009', grn_date: '2025-01-31', rack: 'R1', current_stock: 7, aging_days: 365 },
    { item_name: 'Fennel', gr_no: 'Z0003', grn_date: '2025-07-01', rack: 'R2', current_stock: 50, aging_days: 200, aging_bucket: '121-240' },
    { item_name: 'Fennel', gr_no: 'Z0004', grn_date: '2026-01-01', rack: 'R2', current_stock: 7, aging_days: 10, aging_bucket: '0-120' },
    { item_name: 'Aniseed', gr_no: 'Z0005', grn_date: '2025-05-20', rack: 'R3', current_stock: 9, aging_days: 241, aging_bucket: '241-364' },
    { item_name: 'Aniseed', gr_no: 'Z0006', grn_date: '2025-02-01', rack: 'R3', current_stock: 4, aging_days: 364 },
    { item_name: 'Aniseed', gr_no: 'Z0007', grn_date: '2025-10-01', rack: 'R3', current_stock: 1, aging_days: 120 },
  ] } };

test('with a bucket only the stock lines of that bucket are listed, and units, average age and lots over 364 days are theirs, in English and Gujarati', () => {
  const cases = {
    'over-364': { numbers: ['Z0001', 'Z0002', 'Z0009'], figures: ['57', '378', '3'], word: ['Over 364 days', '૩૬૪ દિવસથી વધુ'] },
    '241-364': { numbers: ['Z0006', 'Z0005'], figures: ['13', '303', '0'], word: ['241–364 days', '૨૪૧–૩૬૪ દિવસ'] },
    '121-240': { numbers: ['Z0003'], figures: ['50', '200', '0'], word: ['121–240 days', '૧૨૧–૨૪૦ દિવસ'] },
    '0-120': { numbers: ['Z0007', 'Z0004'], figures: ['8', '65', '0'], word: ['0–120 days', '૦–૧૨૦ દિવસ'] },
  };
  for (const [bucket, expected] of Object.entries(cases)) {
    const en = documentWith(agingRequest({ bucket }), agingMix);
    assert.deepEqual(en.built.rows.map(row => row[1]), expected.numbers, bucket);
    assert.deepEqual(en.built.summary, [['Units in stock', expected.figures[0]], ['Average age (days)', expected.figures[1]], ['Lots over 364 days', expected.figures[2]]], bucket);
    assert.equal(en.built.totals[4], expected.figures[0], 'the totals row agrees with the summary');
    assert.deepEqual(en.filters, [['Customer', 'Amar Traders'], ['Stock age', expected.word[0]], ['Sort by', 'Stock age (days) (descending)'],
      ['', 'Last updated 12-10-2026 13:30 IST']], bucket);
    assert.equal(en.html.split(`<span class="filter"><strong>Stock age:</strong> ${expected.word[0]}</span>`).length - 1, 2, bucket);

    const gu = documentWith(agingRequest({ bucket, lang: 'gu' }), agingMix);
    assert.deepEqual(gu.built.rows.map(row => row[1]), expected.numbers, bucket);
    assert.deepEqual(gu.built.summary, [['સ્ટોકમાં નંગ', expected.figures[0]], ['સરેરાશ કેટલા દિવસથી (દિવસ)', expected.figures[1]], ['૩૬૪ દિવસથી વધુ જૂના જથ્થા', expected.figures[2]]]);
    assert.deepEqual(gu.filters[1], ['કેટલા દિવસથી', expected.word[1]]);
    assert.equal(gu.html.split(`<span class="filter"><strong>કેટલા દિવસથી:</strong> ${expected.word[1]}</span>`).length - 1, 2, bucket);
  }
  // Without a bucket: all eight lines and the RPC's own figures, and no stock age line.
  const all = documentWith(agingRequest(), agingMix);
  assert.equal(all.built.rows.length, 8);
  assert.deepEqual(all.built.summary, [['Units in stock', '128'], ['Average age (days)', '196'], ['Lots over 364 days', '3']]);
  assert.ok(!all.filters.some(([key]) => key === 'Stock age'));
  // A line with no bucket and no age is listed only without a choice; a bucket with no line lists nothing and counts 0.
  const odd = structuredClone(fixtures['stock-aging'].customer);
  odd.data.items.push({ item_name: 'Mustard', gr_no: 'Z0042', current_stock: 3 });
  assert.equal(documentWith(agingRequest(), odd).built.rows.length, 3);
  for (const bucket of ['0-120', '121-240', '241-364', 'over-364']) assert.ok(!documentWith(agingRequest({ bucket }), odd).html.includes('Z0042'), bucket);
  const none = documentWith(agingRequest({ bucket: 'over-364' }), fixtures['stock-aging'].customer);
  assert.deepEqual([none.built.rows, none.built.totals], [[], null]);
  assert.deepEqual(none.built.summary, [['Units in stock', '0'], ['Average age (days)', '0'], ['Lots over 364 days', '0']]);
  // The RPC is asked as without the choice.
  assert.deepEqual(reportLevel(agingRequest({ bucket: 'over-364' })).rpc(agingRequest({ bucket: 'over-364' })), reportLevel(agingRequest()).rpc(agingRequest()));
});

test('the search of the item stock summary goes to its RPC and is named in quotes on the document, escaped, in English and Gujarati', () => {
  const defaults = { p_limit: maxReportRows + 1, p_offset: 0, p_sort_by: 'item_name', p_sort_order: 'asc' };
  for (const level of ['customer', 'all']) {
    const one = level === 'customer' ? { customer_id: customer } : {};
    const req = itemRequest({ ...one, search: '  cumin ' });
    assert.deepEqual(reportLevel(req).rpc(req), { name: 'get_item_wise_stock_list',
      args: { p_customer_id: level === 'customer' ? customer : null, p_search_query: 'cumin', ...defaults } }, level);
    const sorted = itemRequest({ ...one, search: 'cumin', sort: { field: 'stock', order: 'desc' } });
    assert.deepEqual(reportLevel(sorted).rpc(sorted).args, { p_customer_id: level === 'customer' ? customer : null, p_search_query: 'cumin', ...defaults,
      p_sort_by: 'total_stock', p_sort_order: 'desc' });
    // A blank search is none: the RPC gets null, as without one.
    for (const search of ['', '   ']) assert.equal(reportLevel(itemRequest({ ...one, search })).rpc(itemRequest({ ...one, search })).args.p_search_query, null);
  }
  // The RPC's answer to a search is the rows it found, with their count and summary (migration 52), printed as they come.
  const found = { success: true, data: { total_count: 1, summary: { total_stock: 90, total_qty: 150, item_count: 1 }, items: [
    { item_name: 'Cumin', packaging: 'Bag', grn_count: 2, total_qty: 150, total_stock: 90 }] } };
  const en = documentWith(itemRequest({ search: 'cumin' }), found, null);
  assert.deepEqual(en.built.rows, [['Cumin', 'Bag', '2', '150', '90']]);
  assert.deepEqual(en.built.summary, [['Items', '1'], ['Units in stock', '90'], ['Received quantity', '150']]);
  assert.deepEqual(en.filters, [['Customer', 'All customers'], ['Search', '“cumin”'], ['Sort by', 'Item (ascending)'], ['', 'Last updated 12-10-2026 13:30 IST']]);
  assert.equal(en.html.split('<span class="filter"><strong>Search:</strong> “cumin”</span>').length - 1, 2);
  const gu = documentWith(itemRequest({ search: 'જીરું', lang: 'gu', customer_id: customer }), found);
  assert.deepEqual(gu.filters[1], ['શોધ', '“જીરું”']);
  assert.equal(gu.html.split('<span class="filter"><strong>શોધ:</strong> “જીરું”</span>').length - 1, 2);
  // The search is the caller's own text: it is escaped like every value of the document.
  const attack = documentWith(itemRequest({ search: '<img src=x onerror=alert(1)>&"' }), found, null);
  assert.ok(!attack.html.includes('<img'));
  assert.equal(attack.html.split('“&lt;img src=x onerror=alert(1)&gt;&amp;&quot;”').length - 1, 2);
  // Without a search (or with a blank one) the document is the one it was.
  for (const search of [undefined, null, '', '  ']) {
    const plain = documentWith(itemRequest({ search }), fixtures['item-stock-summary'].all, null);
    assert.equal(plain.html, documentWith(itemRequest(), fixtures['item-stock-summary'].all, null).html);
    assert.ok(!plain.filters.some(([key]) => key === 'Search'));
  }
});

test('a request with every choice null prints byte for byte what the request without them prints, for every report, level and language', () => {
  let compared = 0;
  for (const report of reportNames) for (const level of ['customer', 'all']) for (const lang of ['en', 'gu']) {
    const base = { report, lang, ...periodOf(report), ...(level === 'customer' ? { customer_id: customer } : {}) };
    const name = level === 'customer' ? 'Amar Traders' : null;
    const without = documentWith(parseReportRequest(base), fixtures[report][level], name);
    const withNulls = documentWith(parseReportRequest({ ...base, invoicing: null, bucket: null, search: null }), fixtures[report][level], name);
    assert.equal(withNulls.html, without.html, `${report} ${level} ${lang}`);
    compared += 1;
  }
  assert.equal(compared, 28);
});

test('the handler echoes invoicing and bucket in the answer\'s document when they are set, and never the search', () => {
  const handler = readFileSync(new URL('../functions/_shared/report-pdf.ts', import.meta.url), 'utf8');
  assert.match(handler, /if \(request\.invoicing\) document\.invoicing = request\.invoicing;/);
  assert.match(handler, /if \(request\.bucket\) document\.bucket = request\.bucket;/);
  assert.ok(handler.indexOf('document.status = request.status') < handler.indexOf('document.invoicing = request.invoicing'));
  assert.ok(handler.indexOf('document.bucket = request.bucket') < handler.indexOf('rows_count: report.rows.length'));
  assert.doesNotMatch(handler, /document\.search|request\.search|search:/, 'the search is never in the answer');
  // Nothing of a request is logged by the handler or the request parser.
  const parser = readFileSync(new URL('../functions/_shared/report-request.ts', import.meta.url), 'utf8');
  for (const source of [handler, parser]) assert.doesNotMatch(source, /console\./);
});

// WH-125: two items may share a name and differ in packaging (migration 144), so the customer stock aging PDF prints the word beside the name.
const agingLine = (grNo, itemName, extra = {}) => ({ item_name: itemName, gr_no: grNo, grn_date: '2026-01-05', rack: 'R1', current_stock: 10,
  aging_days: 5, dispatch_info: { last_dispatch_date: null }, ...extra });
const agingItemCells = items => {
  const built = buildReport(parseReportRequest({ report: 'stock-aging', customer_id: customer }),
    unwrapReportBody({ success: true, data: { summary: { total_quantity: 1 }, items } }));
  assert.equal(built.columns[0].label, 'Item');
  return Object.fromEntries(built.rows.map(row => [row[1], row[0]]));
};

test('the stock aging PDF prints an item with its packaging word beside the name', () => {
  assert.deepEqual(agingItemCells([agingLine('Z1', 'Egg', { packaging: 'Box' })]), { Z1: 'Egg · Box' });
});

test('the stock aging PDF keeps two items with one name apart by their packaging word', () => {
  const cells = agingItemCells([agingLine('Z1', 'Egg', { packaging: 'Box' }), agingLine('Z2', 'Egg', { packaging: 'Trey' })]);
  assert.deepEqual(cells, { Z1: 'Egg · Box', Z2: 'Egg · Trey' });
  assert.notEqual(cells.Z1, cells.Z2);
});

test('the stock aging PDF prints the name alone for an empty, blank or missing packaging word', () => {
  const cells = agingItemCells([agingLine('Z1', 'Egg', { packaging: '' }), agingLine('Z2', 'Egg', { packaging: '   ' }),
    agingLine('Z3', 'Egg'), agingLine('Z4', 'Egg', { packaging: null })]);
  assert.deepEqual(cells, { Z1: 'Egg', Z2: 'Egg', Z3: 'Egg', Z4: 'Egg' });
});
