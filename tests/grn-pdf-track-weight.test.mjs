// WH-605 follow-up 2: the GRN PDF prints an em dash in "Kg each" for a line of a per-unit item (items.track_weight = false), even when
// an old line still stores a weight; a weighed item prints its weight. The real handler runs; only the network (PostgREST, storage,
// the PDF renderer) is faked. The fake PostgREST answers the `items(track_weight)` embed only when the request asks for it, as the
// real one does, so a request without the embed prints the stored weight.
import test from 'node:test';
import assert from 'node:assert/strict';
import { SignJWT } from '../functions/vendor/jose.mjs';

const SECRET = 'test-secret-test-secret-test-secret-0123';
const USER = '11111111-2222-4333-8444-555555555555';
const GRN = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
const lines = [
  { id: '00000000-0000-4000-8000-000000000001', item_name: 'Egg Trey', packaging: 'Trey', qty: 30, stock: 30, weight: 1.5, rack: 'A1', package_mark: 'M1', items: { track_weight: false } },
  { id: '00000000-0000-4000-8000-000000000002', item_name: 'Potato Bag', packaging: 'Bag', qty: 10, stock: 10, weight: 50, rack: 'B1', package_mark: 'M2', items: { track_weight: true } },
  { id: '00000000-0000-4000-8000-000000000003', item_name: 'Onion Sack', packaging: 'Sack', qty: 5, stock: 5, weight: 25, rack: 'B2', package_mark: 'M3', items: null },
  { id: '00000000-0000-4000-8000-000000000004', item_name: 'Pea Crate', packaging: 'Crate', qty: 4, stock: 4, weight: 0, rack: 'B3', package_mark: 'M4', items: [{ track_weight: false }] },
];

async function printGrn() {
  const oldDeno = globalThis.Deno; const oldFetch = globalThis.fetch;
  const env = { SUPABASE_URL: 'http://rest.test', SUPABASE_ANON_KEY: 'anon', SUPABASE_SERVICE_ROLE_KEY: 'service', JWT_SECRET: SECRET, SUPABASE_PUBLIC_URL: 'https://pub.test' };
  globalThis.Deno = { env: { get: key => env[key] } };
  const requests = []; let html = '';
  globalThis.fetch = async (url, init = {}) => {
    const u = new URL(String(url)); requests.push(u);
    const json = (body, headers = {}) => new Response(JSON.stringify(body), { headers: { 'content-type': 'application/json', ...headers } });
    if (u.pathname.endsWith('/user_profiles')) return json([{ id: 'p1', auth_user_id: USER, name: 'Sim', role: 'staff', active: true }]);
    if (u.pathname.endsWith('/rpc/operator_pdf_take')) return json({ success: true, data: { id: 'pdf-1' } });
    if (u.pathname.endsWith('/rpc/operator_pdf_give_back')) return json({ success: true });
    if (u.pathname.endsWith('/goodsreceived')) {
      if (u.searchParams.get('select')?.includes('import_batch_id')) return json([{ id: GRN, import_batch_id: null, gr_no: 'G1' }]);
      return json({ id: GRN, gr_no: 'G1', date: '2026-12-01', customer_name: 'Fictional Traders' });
    }
    if (u.pathname.endsWith('/goodsreceived_trl')) {
      const embed = (u.searchParams.get('select') ?? '').includes('items(track_weight)');
      const rows = lines.map(({ items, ...line }) => (embed ? { ...line, items } : line));
      return json(rows, { 'content-range': `0-${rows.length - 1}/${rows.length}` });
    }
    if (u.pathname.endsWith('/system_settings')) return json({ value: 'Test Warehouse' });
    if (u.pathname.endsWith('/render')) { html = await init.body.get('files').text(); return new Response('%PDF-1.4 %%EOF'); }
    if (u.pathname.includes('/object/sign/')) return json({ signedURL: '/object/sign/documents/x.pdf?token=t' });
    if (u.pathname.includes('/object/')) return json({ Key: 'documents/x.pdf' });
    throw new Error(`unexpected request ${u}`);
  };
  try {
    const token = await new SignJWT({ role: 'authenticated', sub: USER }).setProtectedHeader({ alg: 'HS256' }).setIssuer('supabase').setExpirationTime('5m').sign(new TextEncoder().encode(SECRET));
    const { documentPdf } = await import('../functions/_shared/document-pdf.ts');
    const response = await documentPdf('grn')(new Request('http://f.test/pdf', { method: 'POST', headers: { authorization: `Bearer ${token}`, 'content-type': 'application/json' }, body: JSON.stringify({ id: GRN }) }));
    return { response, html, requests };
  } finally { globalThis.Deno = oldDeno; globalThis.fetch = oldFetch; }
}

const kgCell = (html, item) => {
  const row = html.match(new RegExp(`<tr>(?:(?!</tr>).)*${item}(?:(?!</tr>).)*</tr>`, 's'))?.[0] ?? '';
  const cells = [...row.matchAll(/<td[^>]*>(.*?)<\/td>/gs)].map(match => match[1].trim());
  assert.equal(cells.length, 7, `${item}: a row of seven cells`);
  return cells[4];
};

test('the GRN PDF asks for the items(track_weight) embed on the lines, and prints Kg each per item kind', async () => {
  const { response, html, requests } = await printGrn();
  assert.equal(response.status, 200);
  const lineRead = requests.find(url => url.pathname.endsWith('/goodsreceived_trl'));
  assert.match(lineRead.searchParams.get('select'), /,items\(track_weight\)$/);
  assert.equal(kgCell(html, 'Egg Trey'), '—', 'per-unit item with an old stored weight prints an em dash');
  assert.equal(kgCell(html, 'Pea Crate'), '—', 'the embed as a one-element list, weight 0');
  assert.equal(kgCell(html, 'Potato Bag'), '50', 'a weighed item prints its weight');
  assert.equal(kgCell(html, 'Onion Sack'), '25', 'a line with no item row prints the stored weight');
});
