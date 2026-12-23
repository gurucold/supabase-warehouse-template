import { test } from 'node:test';
import assert from 'node:assert/strict';
import { BadPhoto, cleanJpeg, MAX_SEGMENTS, MAX_SIDE } from '../functions/read-grn-page/jpeg.ts';
import { buildReading, grnNumber, wholeNumber } from '../functions/read-grn-page/checks.ts';
import { placeDivider } from '../functions/read-grn-page/places.ts';
import { matchName, MAX_CHOICES, plainDigits } from '../functions/read-grn-page/names.ts';
import { HEADER_FIELDS, LINE_FIELDS, parseAnswer } from '../functions/read-grn-page/prompt.ts';

// Minimal valid JPEG builder (fictional pixel bytes, optional APP1/EXIF/GPS, COM, Adobe APP14, trailing data).
function makeJpeg({
  sofMarker = 0xc0, // 0xc0 baseline, 0xc2 progressive
  width = 1200,
  height = 1600,
  segments = [],
  scanData = [0x11, 0x22, 0xff, 0x00, 0x33],
  trailing = [],
  omitEoi = false,
} = {}) {
  const sof = [
    0xff, sofMarker, 0x00, 0x0b, 0x08,
    (height >> 8) & 0xff, height & 0xff,
    (width >> 8) & 0xff, width & 0xff,
    0x01, 0x01, 0x11, 0x00,
  ];
  const sos = [0xff, 0xda, 0x00, 0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00];
  return Uint8Array.from([
    0xff, 0xd8,
    ...segments.flat(),
    ...sof,
    ...sos,
    ...scanData,
    ...(omitEoi ? [] : [0xff, 0xd9]),
    ...trailing,
  ]);
}

function exifSegmentWithGpsAndOrientation(orientationValue = 1) {
  const gpsText = [...'GPS-SECRET-23.0225N-72.5714E'].map(c => c.charCodeAt(0));
  const payload = [
    0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // "Exif\0\0"
    0x4d, 0x4d, 0x00, 0x2a, 0x00, 0x00, 0x00, 0x08, // big endian TIFF header
    0x00, 0x01, // 1 IFD entry
    0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, orientationValue, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00,
    ...gpsText,
  ];
  const len = payload.length + 2;
  return [0xff, 0xe1, (len >> 8) & 0xff, len & 0xff, ...payload];
}

function segment(marker, bytes) {
  const len = bytes.length + 2;
  return [0xff, marker, (len >> 8) & 0xff, len & 0xff, ...bytes];
}

function emptyField() {
  return { value: '', doubt: false, reason: '' };
}

function field(value, doubt = false, reason = '') {
  return { value, doubt, reason };
}

function makePage({ page = {}, header = {}, lines = [] } = {}) {
  const h = Object.fromEntries(HEADER_FIELDS.map(k => [k, emptyField()]));
  for (const [k, v] of Object.entries(header)) h[k] = typeof v === 'string' ? field(v) : v;
  return {
    page: {
      is_register_page: true,
      grn_count_on_page: 1,
      cut_off: false,
      cut_off_fields: [],
      unreadable: false,
      ...page,
    },
    header: h,
    lines: lines.map(raw => {
      const l = Object.fromEntries(LINE_FIELDS.map(k => [k, emptyField()]));
      for (const [k, v] of Object.entries(raw)) {
        if (k === 'struck_out') continue;
        l[k] = typeof v === 'string' ? field(v) : v;
      }
      return { ...l, struck_out: Boolean(raw.struck_out) };
    }),
  };
}

const SAMPLE_LISTS = {
  customers: [
    { id: 'cust-1', name: 'Sample Farms' },
    { id: 'cust-2', name: 'Alpha Traders' },
    { id: 'cust-3', name: 'Beta Traders' },
    { id: 'cust-4', name: 'Demo Cold Exports' },
  ],
  items: [
    { id: 'item-potato', name: 'Potato', packing: '50 kg Bag', weighed: true },
    { id: 'item-onion', name: 'Onion', packing: '25 kg Crate', weighed: false },
    { id: 'item-garlic', name: 'Garlic', packing: '40 kg Bag', weighed: true },
    { id: 'item-ginger', name: 'Ginger', packing: '40 kg Bag', weighed: true },
  ],
  supervisors: [
    { id: 'sup-1', name: 'Arjun Mehta', also: 'A. Mehta' },
    { id: 'sup-2', name: 'Kiran Desai', also: null },
  ],
  // The starting rack lists of migration 131, plus C3, which this fictional facility has added under "Rack buttons" (WH-810).
  places: { floor: ['BASE', 'F1', 'F2', 'F3', 'F4'], chamber: ['C4', 'C7', 'C2', 'Anti-Ch', 'C3'] },
};

// ----- jpeg.ts --------------------------------------------------------------------------------------------------------------------------

test('cleanJpeg strips APP1/EXIF/GPS, APP0, COM and trailing bytes from baseline and progressive JPEGs', () => {
  const gpsSecret = 'GPS-SECRET-23.0225N-72.5714E';
  const commentText = 'PHONE-MODEL-DEMO-123';
  const trailingText = 'SECOND-EMBEDDED-THUMBNAIL';
  const adobePayload = [...'Adobe'].map(c => c.charCodeAt(0)).concat([0x00, 0x64, 0x00, 0x00, 0x00, 0x00, 0x00]);
  for (const sofMarker of [0xc0, 0xc2]) {
    const raw = makeJpeg({
      sofMarker,
      segments: [
        segment(0xe0, [...'JFIF\0'].map(c => c.charCodeAt(0)).concat([0x01, 0x01])),
        exifSegmentWithGpsAndOrientation(1),
        segment(0xfe, [...commentText].map(c => c.charCodeAt(0))),
        segment(0xee, adobePayload),
      ],
      trailing: [...trailingText].map(c => c.charCodeAt(0)),
    });
    const cleaned = cleanJpeg(raw);
    const asLatin1 = Buffer.from(cleaned).toString('latin1');
    assert.equal(cleaned[0], 0xff);
    assert.equal(cleaned[1], 0xd8);
    assert.equal(cleaned[cleaned.length - 2], 0xff);
    assert.equal(cleaned[cleaned.length - 1], 0xd9);
    assert.equal(asLatin1.includes(gpsSecret), false, 'GPS metadata must be stripped');
    assert.equal(asLatin1.includes('Exif'), false, 'orientation=1 EXIF must be stripped completely');
    assert.equal(asLatin1.includes(commentText), false, 'COM segment must be stripped');
    assert.equal(asLatin1.includes(trailingText), false, 'trailing bytes after EOI must be stripped');
    assert.equal(asLatin1.includes('Adobe'), true, 'Adobe color segment must be preserved');
    // Image frame and scan markers must stay intact.
    assert.ok(cleaned.includes(sofMarker), 'SOF marker must remain');
    assert.ok(cleaned.includes(0xda), 'SOS marker must remain');
  }
});

test('cleanJpeg preserves non-normal orientation tag alone without GPS data', () => {
  const raw = makeJpeg({ segments: [exifSegmentWithGpsAndOrientation(6)] });
  const cleaned = cleanJpeg(raw);
  const asLatin1 = Buffer.from(cleaned).toString('latin1');
  assert.equal(asLatin1.includes('GPS-SECRET'), false);
  assert.equal(asLatin1.includes('Exif\0\0'), true);
  // Minimal orientation segment is exactly 36 bytes after SOI.
  assert.equal(cleaned[2], 0xff);
  assert.equal(cleaned[3], 0xe1);
  assert.equal(cleaned[4], 0x00);
  assert.equal(cleaned[5], 0x22);
  assert.equal(cleaned[31], 6);
});

test('cleanJpeg refuses non-JPEG, truncated, missing-scan and oversized dimension JPEGs', () => {
  // PNG header
  assert.throws(() => cleanJpeg(Uint8Array.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])), BadPhoto);
  // Empty
  assert.throws(() => cleanJpeg(new Uint8Array(0)), BadPhoto);
  // Truncated before EOI / missing scan
  assert.throws(() => cleanJpeg(makeJpeg({ omitEoi: true })), BadPhoto);
  assert.throws(() => cleanJpeg(Uint8Array.from([0xff, 0xd8, 0xff, 0xd9])), BadPhoto);
  // > 8000 px on either side
  assert.throws(() => cleanJpeg(makeJpeg({ width: MAX_SIDE + 1, height: 100 })), err => err instanceof BadPhoto && err.message === 'too large');
  assert.throws(() => cleanJpeg(makeJpeg({ width: 100, height: MAX_SIDE + 1 })), err => err instanceof BadPhoto && err.message === 'too large');
  // Boundary: exactly 8000 px is accepted.
  assert.doesNotThrow(() => cleanJpeg(makeJpeg({ width: MAX_SIDE, height: MAX_SIDE })));
});

test('cleanJpeg rejects lone markers outside SOS and allows restart markers inside SOS', () => {
  for (const lone of [0x01, 0xd0, 0xd1, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7]) {
    const raw = makeJpeg({ segments: [[0xff, lone]] });
    assert.throws(() => cleanJpeg(raw), err => err instanceof BadPhoto && err.message === 'damaged', `0x${lone.toString(16)} outside SOS`);
  }

  const scanWithRestarts = [0x11, 0xff, 0xd0, 0x22, 0xff, 0xd1, 0xff, 0xd2, 0xff, 0xd3, 0xff, 0xd4, 0xff, 0xd5, 0xff, 0xd6, 0xff, 0xd7, 0x33];
  const cleaned = cleanJpeg(makeJpeg({ scanData: scanWithRestarts }));
  const sosIdx = cleaned.indexOf(0xda);
  assert.ok(sosIdx >= 0, 'SOS marker must remain');
  const tail = [...cleaned.slice(sosIdx + 9, -2)];
  assert.deepEqual(tail, scanWithRestarts, 'restart markers inside SOS must be preserved');
});

test('cleanJpeg enforces MAX_SEGMENTS on kept and skipped segments while allowing valid counts', () => {
  const emptyDqt = [0xff, 0xdb, 0x00, 0x02];
  const emptyCom = [0xff, 0xfe, 0x00, 0x02];

  // Exactly MAX_SEGMENTS total segments (MAX_SEGMENTS - 2 extra + SOF + SOS) passes.
  const atLimit = makeJpeg({ segments: Array(MAX_SEGMENTS - 2).fill(emptyDqt) });
  assert.doesNotThrow(() => cleanJpeg(atLimit));

  // Exceeding MAX_SEGMENTS with kept segments (FF DB 00 02) throws 'too many segments'.
  const keptFlood = makeJpeg({ segments: Array(MAX_SEGMENTS + 1).fill(emptyDqt) });
  assert.throws(() => cleanJpeg(keptFlood), err => err instanceof BadPhoto && err.message === 'too many segments');

  // Exceeding MAX_SEGMENTS with skipped segments (FF FE 00 02) throws 'too many segments'.
  const skippedFlood = makeJpeg({ segments: Array(MAX_SEGMENTS + 1).fill(emptyCom) });
  assert.throws(() => cleanJpeg(skippedFlood), err => err instanceof BadPhoto && err.message === 'too many segments');

  // Off-by-one boundary: MAX_SEGMENTS - 1 extra + SOF + SOS = MAX_SEGMENTS + 1 segments throws.
  const oneOver = makeJpeg({ segments: Array(MAX_SEGMENTS - 1).fill(emptyCom) });
  assert.throws(() => cleanJpeg(oneOver), err => err instanceof BadPhoto && err.message === 'too many segments');
});

// ----- checks.ts ------------------------------------------------------------------------------------------------------------------------

test('buildReading leaves empty boxes empty with no marks or invented values (criterion 3)', () => {
  const reading = buildReading(makePage(), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.deepEqual(reading.grnNumber, { value: null, read: null, marks: [] });
  assert.deepEqual(reading.date, { value: null, read: null, marks: [] });
  assert.deepEqual(reading.vehicle, { value: null, read: null, marks: [] });
  assert.deepEqual(reading.remarks, { value: null, read: null, marks: [] });
  assert.deepEqual(reading.customer, { value: null, name: null, read: null, choices: [], marks: [] });
  assert.deepEqual(reading.sender, { value: null, name: null, read: null, choices: [], marks: [] });
  assert.deepEqual(reading.supervisor, { value: null, name: null, read: null, choices: [], marks: [] });
  assert.equal(reading.hasThrough, false);
  assert.equal(reading.headingItem, null);
  assert.deepEqual(reading.lines, []);
  assert.equal(reading.pageTotal, null);
});

test('buildReading converts Gujarati digits and runs every server check (criterion 4)', () => {
  assert.equal(plainDigits('૧૨૩૪૫૬૭૮૯૦'), '1234567890');
  assert.equal(wholeNumber('૧,૨૫૦ kg'), 1250);
  const divide = placeDivider(SAMPLE_LISTS.places);
  assert.deepEqual(divide('12', 'BASE', 'C3'), { rack: '12', floor: 'BASE', chamber: 'C3', unsure: false });
  // WH-810 (spec 3b step 3): no shape of a rack is written in the code any more, so what holds no label is the rack, joined.
  assert.deepEqual(divide('BAD/RACK/ZZZ', '', ''), { rack: 'BADRACKZZZ', floor: '', chamber: '', unsure: false });
  // Two floors still cannot be divided (step 5).
  assert.equal(divide('12', 'BASE', 'F2'), null);

  // Today and yesterday pass without date mark; older or impossible date marks `date`.
  const todayPage = makePage({
    header: {
      grn_prefix: 'G-',
      grn_number: '૧૦૫',
      date_day: '૨૧',
      date_month: '૧૨',
      date_year: '૨૬',
      truck_no: 'GJ-01-AB-1234',
      from: 'Sample Farms',
      page_total: '૩૦',
    },
    lines: [
      {
        particulars: 'Potato',
        packing: '50 kg Bag',
        quantity: '૨૦',
        approx_wt_kg: '૫૦',
        rack: '1',
        floor: 'F2',
        chamber: 'C3',
        party_mark: field('M1', true, 'found from notes'),
      },
      {
        particulars: 'Onion',
        packing: '25 kg Crate',
        quantity: '૧૦',
        approx_wt_kg: '25', // Onion is weighed: false -> noWeight
        rack: 'WEIRD!@#',
        floor: '',
        chamber: '',
      },
    ],
  });
  const ok = buildReading(todayPage, SAMPLE_LISTS, { today: '2026-12-22', numberUsed: true });
  assert.equal(ok.grnNumber.value, 'G-105');
  assert.deepEqual(ok.grnNumber.marks, [{ reason: 'numberUsed' }]);
  assert.equal(ok.date.value, '2026-12-21');
  assert.deepEqual(ok.date.marks, []);
  assert.equal(ok.vehicle.value, 'GJ01AB1234');
  assert.deepEqual(ok.vehicle.marks, []);
  assert.deepEqual(ok.pageTotal, { total: 30, sum: 30, matches: true });
  assert.deepEqual(ok.lines[0].mark.marks, [{ reason: 'fromNotes' }]);
  assert.equal(ok.lines[0].weight.value, 50);
  assert.deepEqual(ok.lines[0].rack, { value: '1', read: null, marks: [] });
  assert.deepEqual(ok.lines[0].floor, { value: 'F2', read: null, marks: [] });
  assert.deepEqual(ok.lines[0].chamber, { value: 'C3', read: null, marks: [] });
  assert.equal(ok.lines[1].weight.value, null);
  assert.equal(ok.lines[1].weight.read, '25');
  assert.deepEqual(ok.lines[1].weight.marks, [{ reason: 'noWeight' }]);
  // WH-810 (spec 3b steps 3 and 8): a rack is free text; one the reader did not doubt is filled as read, without a mark.
  assert.deepEqual(ok.lines[1].rack, { value: 'WEIRD!@#', read: null, marks: [] });

  // Old date, impossible date, bad vehicle, mismatched pageTotal, hardToRead, cutOff, struckOut.
  const badPage = makePage({
    page: { cut_off: true, cut_off_fields: ['header.remarks', 'lines[0].quantity'] },
    header: {
      date_day: '31',
      date_month: '02',
      date_year: '2026',
      truck_no: 'NOT-A-TRUCK',
      remarks: 'note here',
      page_total: '50',
    },
    lines: [
      {
        particulars: 'Potato',
        quantity: '10',
        party_mark: field('X9', true, 'blurry ink'),
      },
      {
        particulars: 'Garlic',
        quantity: field('5', true, 'crossed out line'),
        struck_out: false,
      },
      {
        particulars: 'Onion',
        quantity: '99',
        struck_out: true, // dropped completely
      },
    ],
  });
  const bad = buildReading(badPage, SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(bad.date.value, null);
  assert.equal(bad.date.read, '31/02/2026');
  assert.deepEqual(bad.date.marks, [{ reason: 'date' }]);
  assert.deepEqual(bad.vehicle.marks, [{ reason: 'vehicle' }]);
  assert.deepEqual(bad.remarks.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(bad.pageTotal, { total: 50, sum: 15, matches: false });
  assert.equal(bad.lines.length, 2, 'definitively struck_out line must be removed');
  assert.deepEqual(bad.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(bad.lines[0].mark.marks, [{ reason: 'hardToRead' }]);
  assert.deepEqual(bad.lines[1].marks, [{ reason: 'struckOut' }]);

  // Valid but stale date (not today or yesterday) keeps value and marks `date`.
  const stale = buildReading(makePage({ header: { date_day: '15', date_month: '12', date_year: '2026' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(stale.date.value, '2026-12-15');
  assert.deepEqual(stale.date.marks, [{ reason: 'date' }]);
});

test('grnNumber drops printed G.R.N. No. label and keeps real prefix', () => {
  assert.equal(grnNumber(makePage({ header: { grn_prefix: 'G.R.N. No.', grn_number: '42' } })).value, '42');
  assert.equal(grnNumber(makePage({ header: { grn_prefix: 'AB/', grn_number: '42' } })).value, 'AB/42');
  assert.equal(grnNumber(makePage({ header: { grn_prefix: 'AB/', grn_number: 'AB/42' } })).value, 'AB/42');
});

// ----- names.ts & criterion 5 -----------------------------------------------------------------------------------------------------------

test('name matching fills 1 clear match, marks notExact on spelling drift, and caps choices at 3', () => {
  // Exact match
  const exact = matchName('Sample Farms', SAMPLE_LISTS.customers);
  assert.equal(exact.entry?.id, 'cust-1');
  assert.equal(exact.exact, true);
  assert.deepEqual(exact.choices, []);

  // Near single match (spelling drift) -> filled with notExact and read shown
  const nearPage = makePage({ header: { from: 'Sampl Farms' } });
  const near = buildReading(nearPage, SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(near.customer.value, 'cust-1');
  assert.equal(near.customer.read, 'Sampl Farms');
  assert.deepEqual(near.customer.marks, [{ reason: 'notExact' }]);

  // Two near matches -> empty + severalMatches + <= 3 choices
  const ambig = buildReading(makePage({ header: { from: 'Alpha Tradrs' } }), {
    ...SAMPLE_LISTS,
    customers: [
      { id: 'c1', name: 'Alpha Traders' },
      { id: 'c2', name: 'Alpho Traders' },
      { id: 'c3', name: 'Alphe Traders' },
      { id: 'c4', name: 'Alpha Traderz' },
    ],
  }, { today: '2026-12-22', numberUsed: false });
  assert.equal(ambig.customer.value, null);
  assert.equal(ambig.customer.read, 'Alpha Tradrs');
  assert.deepEqual(ambig.customer.marks, [{ reason: 'severalMatches' }]);
  assert.ok(ambig.customer.choices.length <= MAX_CHOICES);
  assert.ok(ambig.customer.choices.length >= 2);

  // Zero matches -> empty + notInList + read
  const none = buildReading(makePage({ header: { from: 'Unknown Exports Co' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(none.customer.value, null);
  assert.equal(none.customer.read, 'Unknown Exports Co');
  assert.deepEqual(none.customer.marks, [{ reason: 'notInList' }]);
  assert.ok(none.customer.choices.length <= MAX_CHOICES);
});

test('twoNames handles From + Name: one match fills, two matches give readings and <= 3 choices', () => {
  // Only From matches -> fill From
  const oneMatch = buildReading(makePage({ header: { from: 'Sample Farms', name: 'Unknown Person' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(oneMatch.customer.value, 'cust-1');
  assert.deepEqual(oneMatch.customer.marks, []);

  // Both match different customers -> empty with twoNames + both readings
  const conflict = buildReading(makePage({ header: { from: 'Sample Farms', name: 'Alpha Traders' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(conflict.customer.value, null);
  assert.deepEqual(conflict.customer.marks, [{
    reason: 'twoNames',
    readings: [{ label: 'From', text: 'Sample Farms' }, { label: 'Name', text: 'Alpha Traders' }],
  }]);
  assert.deepEqual(conflict.customer.choices.map(c => c.id), ['cust-1', 'cust-2']);
});

// ----- hasThrough & headingItem (criteria 6 & 11) ---------------------------------------------------------------------------------------

test('hasThrough is false without Through and true when Through is written (criterion 6)', () => {
  const withoutThrough = buildReading(makePage({ header: { from: 'Sample Farms' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(withoutThrough.hasThrough, false);
  assert.equal(withoutThrough.sender.value, null);

  const withThrough = buildReading(makePage({ header: { from: 'Sample Farms', through: 'Alpha Traders' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(withThrough.hasThrough, true);
  assert.equal(withThrough.sender.value, 'cust-2');

  const withUnknownThrough = buildReading(makePage({ header: { from: 'Sample Farms', through: 'Mystery Agent' } }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(withUnknownThrough.hasThrough, true);
  assert.equal(withUnknownThrough.sender.value, null);
  assert.deepEqual(withUnknownThrough.sender.marks, [{ reason: 'notInList' }]);
});

// WH-710 point 11, criterion 6a: a "Through" that is only cut off counts as empty, so the app takes the customer as the sender; the sender
// keeps the cutOff mark. Any other doubt about the box keeps hasThrough true, as before.
test('WH-710: a blank Through that is only cut off counts as empty and keeps cutOff on the sender (criterion 6a)', () => {
  const read = (through, page = {}) => buildReading(makePage({ header: { from: 'Sample Farms', through }, page }), SAMPLE_LISTS, FACTS);
  const blankSender = marks => ({ value: null, name: null, read: null, choices: [], marks });

  for (const [label, through, page] of [
    ['named in cut_off_fields', field(''), { cut_off: true, cut_off_fields: ['header.through'] }],
    ['named without the header prefix', field(''), { cut_off: true, cut_off_fields: ['through'] }],
    ['the reader says only that it is cut off', field('', true, 'cut off at the edge of the photo'), {}],
    ['both', field('', true, 'Edge of photo'), { cut_off: true, cut_off_fields: ['header.through'] }],
  ]) {
    const reading = read(through, page);
    assert.equal(reading.hasThrough, false, label);
    assert.deepEqual(reading.sender, blankSender([{ reason: 'cutOff' }]), label);
    assert.equal(reading.customer.value, 'cust-1', label);
  }

  // Any other doubt beside it, or instead of it: the box may hold something, so the sender is not taken from the customer.
  for (const [label, through, page, marks] of [
    ['hard to read', field('', true, 'hard to read'), {}, [{ reason: 'hardToRead' }]],
    ['cut off and hard to read', field('', true, 'cut off, hard to read'), {}, [{ reason: 'cutOff' }]],
    ['cut off and illegible', field('', true, 'illegible'), { cut_off_fields: ['header.through'] }, [{ reason: 'cutOff' }]],
    ['cut off and overwritten', field('', true, 'cut off and overwritten'), {}, [{ reason: 'cutOff' }]],
    ['cut off and struck out', field('', true, 'cut off, struck out'), {}, [{ reason: 'cutOff' }]],
    ['from the notes', field('', true, 'from notes beside the box'), {}, [{ reason: 'fromNotes' }]],
  ]) {
    const reading = read(through, page);
    assert.equal(reading.hasThrough, true, label);
    assert.deepEqual(reading.sender, blankSender(marks), label);
  }

  // Cut off with a part of a name read: a Through, matched as any name (criterion 5).
  const part = read(field('Alpha Trad'), { cut_off_fields: ['header.through'] });
  assert.equal(part.hasThrough, true);
  assert.equal(part.sender.read, 'Alpha Trad');
  assert.ok(part.sender.marks.some(mark => mark.reason === 'cutOff'), JSON.stringify(part.sender.marks));
  // Another box cut off says nothing about Through.
  assert.equal(read(field(''), { cut_off_fields: ['header.remarks'] }).hasThrough, false);
});

// WH-710 point 11 with WH-817 no. 2 (spec section 3 step 8, criterion 6a): cut off and, in the same doubt, words that say something is
// written there (faint, unclear, smudged, partly legible) is another doubt: the sender stays empty with its mark, the customer is not taken.
test('WH-710: cut off with faint, unclear, smudged or partly legible keeps the sender empty with cutOff (criterion 6a)', () => {
  const read = (through, page = {}) => buildReading(makePage({ header: { from: 'Sample Farms', through }, page }), SAMPLE_LISTS, FACTS);
  const blankSender = marks => ({ value: null, name: null, read: null, choices: [], marks });

  for (const [label, through, page] of [
    ['cut off and faint', field('', true, 'cut off at the edge, faint'), {}],
    ['cut off and unclear', field('', true, 'Cut off and unclear'), {}],
    ['cut off and smudged', field('', true, 'edge of photo; smudged'), {}],
    ['cut off and partly legible', field('', true, 'cut-off, partly legible'), {}],
    ['named cut off, the doubt says faint', field('', true, 'faint'), { cut_off: true, cut_off_fields: ['header.through'] }],
    ['named cut off, the doubt says smudged', field('', true, 'SMUDGED'), { cut_off: true, cut_off_fields: ['through'] }],
  ]) {
    const reading = read(through, page);
    assert.equal(reading.hasThrough, true, label);
    assert.deepEqual(reading.sender, blankSender([{ reason: 'cutOff' }]), label);
    // The customer is still matched; it is only not put in as the sender.
    assert.equal(reading.customer.value, 'cust-1', label);
  }

  // Cut off alone still counts as an empty Through (0b9d969), also as "partly cut off".
  for (const [label, through, page] of [
    ['cut off alone', field('', true, 'cut off'), {}],
    ['partly cut off', field('', true, 'partly cut off at the edge of the photo'), {}],
    ['named cut off, no doubt', field(''), { cut_off: true, cut_off_fields: ['header.through'] }],
  ]) {
    const reading = read(through, page);
    assert.equal(reading.hasThrough, false, label);
    assert.deepEqual(reading.sender, blankSender([{ reason: 'cutOff' }]), label);
  }

  // Not widened: "covered by another sheet" alone is not cut off; it is another doubt and the sender stays empty with it.
  const covered = read(field('', true, 'covered by another sheet'));
  assert.equal(covered.hasThrough, true);
  assert.deepEqual(covered.sender, blankSender([{ reason: 'hardToRead' }]));
});

test('headingItem fills blank lines and keeps marks/choices ONLY on headingItem', () => {
  const page = makePage({
    lines: [
      { particulars: 'Potat', packing: '50 kg Bag' }, // heading row alone (no qty/wt/place)
      { quantity: '10', approx_wt_kg: '50' },
      { quantity: '20', approx_wt_kg: '50' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
    ],
  });
  const reading = buildReading(page, SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(reading.lines.length, 3);
  assert.ok(reading.headingItem);
  assert.deepEqual(reading.headingItem.lines, [0, 1]);
  assert.equal(reading.headingItem.value, 'item-potato');
  assert.equal(reading.headingItem.read, 'Potat · 50 kg Bag');
  assert.deepEqual(reading.headingItem.marks, [{ reason: 'notExact' }]);
  // Covered lines receive id/name, NOT duplicated marks/choices/read.
  for (const idx of [0, 1]) {
    assert.equal(reading.lines[idx].item.value, 'item-potato');
    assert.equal(reading.lines[idx].item.name, 'Potato');
    assert.equal(reading.lines[idx].item.read, null);
    assert.deepEqual(reading.lines[idx].item.marks, []);
    assert.deepEqual(reading.lines[idx].item.choices, []);
  }
  assert.equal(reading.lines[2].item.value, 'item-onion');
});

test('parseAnswer rejects malformed JSON and missing fields', () => {
  assert.equal(parseAnswer('not json'), null);
  assert.equal(parseAnswer('{}'), null);
  assert.ok(parseAnswer(JSON.stringify(makePage())));
});

// ----- d60c03f delta rules --------------------------------------------------------------------------------------------------------------

test('rackParts consolidates unsplittable place and hardToRead doubts on rack while preserving cutOff and fromNotes', () => {
  // 1. Unsplittable line -> single rackParts mark on rack, none on floor/chamber, no hardToRead. Since WH-810 (spec 3b steps 3 and 5) an
  //    odd rack alone divides; two floors on one line are what cannot be divided.
  const unsplittable = buildReading(makePage({
    lines: [{ particulars: 'Potato', quantity: '1', rack: 'WEIRD!@#', floor: 'F2 F1', chamber: 'C3' }],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(unsplittable.lines[0].rack.value, null);
  assert.equal(unsplittable.lines[0].rack.read, 'WEIRD!@# / F2 F1 / C3');
  assert.deepEqual(unsplittable.lines[0].rack.marks, [{ reason: 'rackParts' }]);
  assert.deepEqual(unsplittable.lines[0].floor, { value: null, read: null, marks: [] });
  assert.deepEqual(unsplittable.lines[0].chamber, { value: null, read: null, marks: [] });
  const oddRack = buildReading(makePage({
    lines: [{ particulars: 'Potato', quantity: '1', rack: 'WEIRD!@#', floor: 'F2', chamber: 'C3' }],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.deepEqual(oddRack.lines[0].rack, { value: 'WEIRD!@#', read: null, marks: [] });
  assert.deepEqual(oddRack.lines[0].floor, { value: 'F2', read: null, marks: [] });
  assert.deepEqual(oddRack.lines[0].chamber, { value: 'C3', read: null, marks: [] });

  // 2. Reader doubt on ANY of rack, floor, or chamber -> single rackParts on rack, NO hardToRead anywhere, values stay filled in.
  for (const key of ['rack', 'floor', 'chamber']) {
    const line = { particulars: 'Potato', quantity: '1', rack: '12', floor: 'F2', chamber: 'C3' };
    line[key] = field(line[key], true, 'blurry ink');
    const reading = buildReading(makePage({ lines: [line] }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
    assert.equal(reading.lines[0].rack.value, '12', `rack value kept when ${key} is doubtful`);
    assert.equal(reading.lines[0].floor.value, 'F2', `floor value kept when ${key} is doubtful`);
    assert.equal(reading.lines[0].chamber.value, 'C3', `chamber value kept when ${key} is doubtful`);
    assert.deepEqual(reading.lines[0].rack.marks, [{ reason: 'rackParts' }], `rackParts on rack when ${key} is doubtful`);
    assert.deepEqual(reading.lines[0].floor.marks, [], `no hardToRead on floor when ${key} is doubtful`);
    assert.deepEqual(reading.lines[0].chamber.marks, [], `no hardToRead on chamber when ${key} is doubtful`);
  }

  // 3. cutOff and fromNotes stay on their own respective fields even when another part has hardToRead.
  const mixed = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].floor'] },
    lines: [{
      particulars: 'Potato',
      quantity: '1',
      rack: '12',
      floor: 'F2',
      chamber: field('C3', true, 'from notes in margin'),
    }],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.deepEqual(mixed.lines[0].rack.marks, []);
  assert.deepEqual(mixed.lines[0].floor.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(mixed.lines[0].chamber.marks, [{ reason: 'fromNotes' }]);

  const mixedWithDoubt = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].chamber'] },
    lines: [{
      particulars: 'Potato',
      quantity: '1',
      rack: '12',
      floor: field('F2', true, 'smudged digit'),
      chamber: 'C3',
    }],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.deepEqual(mixedWithDoubt.lines[0].rack.marks, [{ reason: 'rackParts' }]);
  assert.deepEqual(mixedWithDoubt.lines[0].floor.marks, []);
  assert.deepEqual(mixedWithDoubt.lines[0].chamber.marks, [{ reason: 'cutOff' }]);
});

test('wholeKg applies only to decimal weights on weighed items, not whole decimals, quantities or non-weighed items', () => {
  const reading = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '1', approx_wt_kg: '52.5' },
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '1', approx_wt_kg: '૫૨.૫' },
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '1', approx_wt_kg: '52.0' },
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '52.5', approx_wt_kg: '50' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '1', approx_wt_kg: '52.5' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '1', approx_wt_kg: field('52.5', true, 'faint ink') },
    ],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });

  // Decimal ASCII weight on weighed item -> wholeKg
  assert.equal(reading.lines[0].weight.value, null);
  assert.equal(reading.lines[0].weight.read, '52.5');
  assert.deepEqual(reading.lines[0].weight.marks, [{ reason: 'wholeKg' }]);

  // Decimal Gujarati weight on weighed item -> wholeKg
  assert.equal(reading.lines[1].weight.value, null);
  assert.equal(reading.lines[1].weight.read, '૫૨.૫');
  assert.deepEqual(reading.lines[1].weight.marks, [{ reason: 'wholeKg' }]);

  // Whole decimal weight "52.0" -> 52, no mark
  assert.equal(reading.lines[2].weight.value, 52);
  assert.equal(reading.lines[2].weight.read, null);
  assert.deepEqual(reading.lines[2].weight.marks, []);

  // Decimal quantity "52.5" -> hardToRead (NOT wholeKg)
  assert.equal(reading.lines[3].quantity.value, null);
  assert.equal(reading.lines[3].quantity.read, '52.5');
  assert.deepEqual(reading.lines[3].quantity.marks, [{ reason: 'hardToRead' }]);

  // Non-weighed item with "52.5" -> noWeight (NEVER wholeKg)
  assert.equal(reading.lines[4].weight.value, null);
  assert.equal(reading.lines[4].weight.read, '52.5');
  assert.deepEqual(reading.lines[4].weight.marks, [{ reason: 'noWeight' }]);

  // Non-weighed item with "52.5" and reader doubt -> noWeight + hardToRead (NEVER wholeKg)
  assert.equal(reading.lines[5].weight.value, null);
  assert.equal(reading.lines[5].weight.read, '52.5');
  assert.deepEqual(reading.lines[5].weight.marks, [{ reason: 'noWeight' }, { reason: 'hardToRead' }]);
});

test('headingItem continues past repeated same item name, stops at different item, and is null when all lines name their item', () => {
  // Repeated same item name keeps heading group going; different item stops it.
  const repeated = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '15' },
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '20' },
      { quantity: '25' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
      { quantity: '6' },
    ],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.ok(repeated.headingItem);
  assert.equal(repeated.headingItem.value, 'item-potato');
  assert.deepEqual(repeated.headingItem.lines, [0, 1, 2, 3]);
  assert.equal(repeated.lines[3].item.value, 'item-potato');
  assert.equal(repeated.lines[4].item.value, 'item-onion');
  // Blank line after a DIFFERENT item stays empty and is NOT covered by headingItem.
  assert.equal(repeated.lines[5].item.value, null);

  // When every line names its item itself, headingItem is null.
  const allNamed = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '20' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
    ],
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(allNamed.headingItem, null);
});

test('customerValue preserves doubt and cutOff from From when From and Name match without duplicating marks', () => {
  // From has doubt: true, Name has no doubt -> hardToRead preserved.
  const fromDoubt = buildReading(makePage({
    header: { from: field('Sample Farms', true, 'blurry ink'), name: 'Sample Farms' },
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(fromDoubt.customer.value, 'cust-1');
  assert.deepEqual(fromDoubt.customer.marks, [{ reason: 'hardToRead' }]);

  // From is cut off, Name is clean -> cutOff preserved.
  const fromCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['from'] },
    header: { from: 'Sample Farms', name: 'Sample Farms' },
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(fromCut.customer.value, 'cust-1');
  assert.deepEqual(fromCut.customer.marks, [{ reason: 'cutOff' }]);

  // Both From and Name have doubt: true -> single hardToRead (not duplicated).
  const bothDoubt = buildReading(makePage({
    header: { from: field('Sample Farms', true, 'faint'), name: field('Sample Farms', true, 'smudged') },
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(bothDoubt.customer.value, 'cust-1');
  assert.deepEqual(bothDoubt.customer.marks, [{ reason: 'hardToRead' }]);
});

test('matchName orders duplicate item names deterministically by packing then id regardless of input order', () => {
  const a = { id: 'item-a', name: 'Potato', packing: '25 kg Bag', weighed: true };
  const b = { id: 'item-b', name: 'Potato', packing: '50 kg Bag', weighed: true };
  const c = { id: 'item-c', name: 'Potato', packing: '50 kg Bag', weighed: true };
  const expected = [
    { id: 'item-a', name: 'Potato', packing: '25 kg Bag' },
    { id: 'item-b', name: 'Potato', packing: '50 kg Bag' },
    { id: 'item-c', name: 'Potato', packing: '50 kg Bag' },
  ];
  for (const permutation of [[a, b, c], [c, b, a], [b, c, a], [c, a, b]]) {
    const res = matchName('Potato', permutation);
    assert.equal(res.entry, null);
    assert.deepEqual(res.choices, expected);
  }
});

// ----- WH-706 criterion 11b & WH-710 #2 -------------------------------------------------------------------------------------------------

const MULTI_PACK_LISTS = {
  ...SAMPLE_LISTS,
  items: [
    { id: 'item-potato-50', name: 'Potato', packing: '50 kg Bag', weighed: true },
    { id: 'item-potato-25', name: 'Potato', packing: '25 kg Crate', weighed: true },
    { id: 'item-potato-10', name: 'Potato', packing: '10 kg Box', weighed: true },
    { id: 'item-onion-25', name: 'Onion', packing: '25 kg Crate', weighed: false },
  ],
};

test('heading group carries changed packing down to blank and same-name lines with single notExact (criterion 11b)', () => {
  // Form 1a: line above NAMES the item with a new packing; blank line below inherits it.
  // Form 2: same-name line without packing below another packing also inherits it with notExact.
  const namedChange = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' }, // heading (dropped)
      { quantity: '10' }, // covered -> index 0
      { particulars: 'Potato', packing: '25 kg Crate', quantity: '20' }, // index 1 (own packing, not carried)
      { quantity: '30' }, // index 2 (blank item + blank packing -> carries 25 kg Crate, notExact)
      { particulars: 'Potato', quantity: '40' }, // index 3 (same name, blank packing -> carries 25 kg Crate, notExact)
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(namedChange.lines.length, 4);
  assert.ok(namedChange.headingItem);
  assert.equal(namedChange.headingItem.value, 'item-potato-50');
  assert.deepEqual(namedChange.headingItem.lines, [0]);
  assert.equal(namedChange.lines[0].item.value, 'item-potato-50');
  assert.deepEqual(namedChange.lines[0].item.marks, []);

  assert.equal(namedChange.lines[1].item.value, 'item-potato-25');
  assert.deepEqual(namedChange.lines[1].item.marks, []);

  assert.equal(namedChange.lines[2].item.value, 'item-potato-25');
  assert.equal(namedChange.lines[2].item.read, null);
  assert.deepEqual(namedChange.lines[2].item.marks, [{ reason: 'notExact' }]);

  assert.equal(namedChange.lines[3].item.value, 'item-potato-25');
  assert.equal(namedChange.lines[3].item.read, null);
  assert.deepEqual(namedChange.lines[3].item.marks, [{ reason: 'notExact' }]);

  // Form 1b: line above is BLANK (no item name) with a new packing; blank line below inherits it.
  // Also verifies a spelling-drift heading name produces notExact ONCE (never duplicated).
  const blankChange = buildReading(makePage({
    lines: [
      { particulars: 'Potat', packing: '50 kg Bag' }, // heading with drift (dropped)
      { quantity: '5' }, // index 0 (covered)
      { packing: '25 kg Crate', quantity: '6' }, // index 1 (blank name, new packing -> own packing, notExact from drift once)
      { quantity: '7' }, // index 2 (blank name, blank packing -> carries 25 kg Crate, notExact ONCE)
      { packing: '10 kg Box', quantity: '8' }, // index 3 (changes again)
      { quantity: '9' }, // index 4 (carries 10 kg Box)
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(blankChange.lines.length, 5);
  assert.ok(blankChange.headingItem);
  assert.equal(blankChange.headingItem.value, 'item-potato-50');
  assert.deepEqual(blankChange.headingItem.marks, [{ reason: 'notExact' }]);
  assert.deepEqual(blankChange.headingItem.lines, [0]);

  assert.equal(blankChange.lines[1].item.value, 'item-potato-25');
  assert.deepEqual(blankChange.lines[1].item.marks, [{ reason: 'notExact' }]);
  assert.equal(blankChange.lines[2].item.value, 'item-potato-25');
  assert.deepEqual(blankChange.lines[2].item.marks, [{ reason: 'notExact' }]);
  assert.equal(blankChange.lines[3].item.value, 'item-potato-10');
  assert.deepEqual(blankChange.lines[3].item.marks, [{ reason: 'notExact' }]);
  assert.equal(blankChange.lines[4].item.value, 'item-potato-10');
  assert.deepEqual(blankChange.lines[4].item.marks, [{ reason: 'notExact' }]);
});

test('carried packing gives NO notExact when the match fails (notInList or severalMatches) (criterion 11b)', () => {
  // notInList: packing does not exist for Potato.
  const noMatch = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' }, // index 0 (covered)
      { packing: '99 kg Sack', quantity: '20' }, // index 1
      { quantity: '30' }, // index 2 (carries 99 kg Sack -> notInList, NO notExact)
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.deepEqual(noMatch.headingItem?.lines, [0]);
  assert.equal(noMatch.lines[2].item.value, null);
  assert.deepEqual(noMatch.lines[2].item.marks, [{ reason: 'notInList' }]);

  // severalMatches: ambiguous spelling with carried packing -> severalMatches, NO notExact.
  const ambigLists = {
    ...SAMPLE_LISTS,
    items: [
      { id: 'item-p-50', name: 'Potato', packing: '50 kg Bag', weighed: true },
      { id: 'item-p-25a', name: 'Potato', packing: '25 kg Bag', weighed: true },
      { id: 'item-p-25b', name: 'Potata', packing: '25 kg Bag', weighed: true },
    ],
  };
  const ambig = buildReading(makePage({
    lines: [
      { particulars: 'Potat', packing: '50 kg Bag' },
      { quantity: '1' }, // index 0 (covered)
      { packing: '25 kg Bag', quantity: '2' }, // index 1
      { quantity: '3' }, // index 2 (carries 25 kg Bag -> severalMatches, NO notExact)
    ],
  }), ambigLists, { today: '2026-12-22', numberUsed: false });

  assert.deepEqual(ambig.headingItem?.lines, [0]);
  assert.equal(ambig.lines[2].item.value, null);
  assert.deepEqual(ambig.lines[2].item.marks, [{ reason: 'severalMatches' }]);
});

test('pure heading row stays as a line when covered is empty, may be struck out, or has its own box cut off (WH-710 #2)', () => {
  // 1. No blank line uses all[0]'s packing (covered has no blank line) -> headingItem is null, all[0] stays with its marks.
  const emptyCovered = buildReading(makePage({
    lines: [
      { particulars: field('Potato', true, 'faint ink'), packing: '50 kg Bag' }, // alone, no amount/place
      { packing: '25 kg Crate', quantity: '10' }, // changes packing immediately
      { quantity: '20' }, // inherits 25 kg Crate (not 50 kg Bag)
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(emptyCovered.headingItem, null);
  assert.equal(emptyCovered.lines.length, 3);
  assert.equal(emptyCovered.lines[0].item.value, 'item-potato-50');
  assert.deepEqual(emptyCovered.lines[0].item.marks, [{ reason: 'hardToRead' }]);
  assert.equal(emptyCovered.lines[1].item.value, 'item-potato-25');
  assert.equal(emptyCovered.lines[2].item.value, 'item-potato-25');
  assert.deepEqual(emptyCovered.lines[2].item.marks, [{ reason: 'notExact' }]);

  // 2. all[0] may be struck out -> stays as lines[0] with struckOut mark; headingItem.lines includes 0.
  const struckTop = buildReading(makePage({
    lines: [
      { particulars: field('Potato', true, 'crossed out line'), packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(struckTop.lines.length, 3);
  assert.deepEqual(struckTop.lines[0].marks, [{ reason: 'struckOut' }]);
  assert.ok(struckTop.headingItem);
  assert.deepEqual(struckTop.headingItem.lines, [0, 1, 2]);
  assert.equal(struckTop.lines[1].item.value, 'item-potato-50');

  // 3. all[0] has one of its own boxes cut off (not cut off on all[1]) -> stays as lines[0] with cutOff mark.
  const cutOwnBox = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(cutOwnBox.lines.length, 3);
  assert.deepEqual(cutOwnBox.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(cutOwnBox.lines[1].quantity.marks, []);
  assert.ok(cutOwnBox.headingItem);
  assert.deepEqual(cutOwnBox.headingItem.lines, [0, 1, 2]);

  // 4. When the whole column is cut off (both all[0] and all[1]), all[0] IS dropped as heading
  // and headingItem.lines indices match the emitted lines array accurately.
  const cutColumn = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' }, // dropped heading
      { quantity: '10' }, // emitted index 0 (covered)
      { packing: '25 kg Crate', quantity: '20' }, // emitted index 1 (not covered)
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '30' }, // emitted index 2 (covered again)
      { quantity: '40' }, // emitted index 3 (covered)
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });

  assert.equal(cutColumn.lines.length, 4);
  assert.ok(cutColumn.headingItem);
  assert.deepEqual(cutColumn.headingItem.lines, [0, 2, 3]);
  assert.equal(cutColumn.lines[0].item.value, 'item-potato-50');
  assert.equal(cutColumn.lines[1].item.value, 'item-potato-25');
  assert.equal(cutColumn.lines[2].item.value, 'item-potato-50');
  assert.equal(cutColumn.lines[3].item.value, 'item-potato-50');
});

// ----- WH-710 points 6, 6b & 8 ----------------------------------------------------------------------------------------------------------

test('WH-710 #6: individually cut-off boxes keep first line unless whole column is cut off', () => {
  // 1a. Amount box (quantity) named for rows 0 and 1 of 3 -> 3 lines, cutOff on first, headingItem.lines [0, 1, 2].
  const twoOfThreeQty = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(twoOfThreeQty.lines.length, 3);
  assert.deepEqual(twoOfThreeQty.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoOfThreeQty.lines[1].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoOfThreeQty.lines[2].quantity.marks, []);
  assert.deepEqual(twoOfThreeQty.headingItem?.lines, [0, 1, 2]);

  // 1b. Place box (rack) named for rows 0 and 1 of 3 -> 3 lines, cutOff on first rack, headingItem.lines [0, 1, 2].
  const twoOfThreeRack = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].rack', 'lines[1].rack'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10', rack: '1' },
      { quantity: '20', rack: '2' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(twoOfThreeRack.lines.length, 3);
  assert.deepEqual(twoOfThreeRack.lines[0].rack.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoOfThreeRack.lines[1].rack.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoOfThreeRack.lines[2].rack.marks, []);
  assert.deepEqual(twoOfThreeRack.headingItem?.lines, [0, 1, 2]);

  // 2. Every row of 3 individually named -> treated as whole column -> 2 lines (row 0 stays heading).
  const allThreeQty = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity', 'lines[2].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(allThreeQty.lines.length, 2);
  assert.deepEqual(allThreeQty.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(allThreeQty.lines[1].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(allThreeQty.headingItem?.lines, [0, 1]);

  // 3a. With a struck-out row NOT named -> not all listed rows named -> row 0 stays a line.
  const struckNotNamed = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20', struck_out: true },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(struckNotNamed.lines.length, 2);
  assert.deepEqual(struckNotNamed.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(struckNotNamed.headingItem?.lines, [0, 1]);

  // 3b. With the struck-out row named too -> all 3 listed rows named -> row 0 goes (heading).
  const struckNamedToo = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity', 'lines[2].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20', struck_out: true },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(struckNamedToo.lines.length, 1);
  assert.deepEqual(struckNamedToo.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(struckNamedToo.headingItem?.lines, [0]);

  // 4. Two listed rows, both individually named -> does NOT count as whole column -> 2 lines (cut corner).
  const twoListedBothNamed = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(twoListedBothNamed.lines.length, 2);
  assert.deepEqual(twoListedBothNamed.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoListedBothNamed.lines[1].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(twoListedBothNamed.headingItem?.lines, [0, 1]);

  // 5. Whole-column name AND lines[0].quantity together -> row 0 stays a line.
  const wholePlusFirst = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['quantity', 'lines[0].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(wholePlusFirst.lines.length, 3);
  assert.deepEqual(wholePlusFirst.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(wholePlusFirst.headingItem?.lines, [0, 1, 2]);
});

test('WH-710 #6b: unread rows with individual cut-off box stay with marks; whole-column and struck-out stay dropped', () => {
  // 6. Last of 3 rows empty with its quantity individually named -> 3 lines, cutOff on the last.
  const lastUnreadQty = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[2].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(lastUnreadQty.lines.length, 3);
  assert.equal(lastUnreadQty.lines[2].item.value, 'item-potato-50');
  assert.deepEqual(lastUnreadQty.lines[2].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(lastUnreadQty.headingItem?.lines, [0, 1, 2]);

  // 7a. Last of 3 rows empty and column named once ('quantity') -> 2 lines (dropped).
  const lastUnreadWholeCol = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(lastUnreadWholeCol.lines.length, 2);

  // 7b. Last of 3 rows empty and column named for every row of 3 -> 2 lines (dropped).
  const lastUnreadAllRows = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity', 'lines[1].quantity', 'lines[2].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(lastUnreadAllRows.lines.length, 2);

  // 8. Empty struck-out row, individually named -> stays out (dropped).
  const emptyStruckCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[2].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      { struck_out: true },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(emptyStruckCut.lines.length, 2);

  // 9. Empty row FIRST (with individual cut-off box) -> stays as line, item empty, heading still kept, headingItem.lines [1, 2].
  const emptyFirst = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[0].quantity'] },
    lines: [
      {},
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(emptyFirst.lines.length, 3);
  assert.equal(emptyFirst.lines[0].item.value, null);
  assert.deepEqual(emptyFirst.lines[0].quantity.marks, [{ reason: 'cutOff' }]);
  assert.equal(emptyFirst.headingItem?.value, 'item-potato-50');
  assert.deepEqual(emptyFirst.headingItem?.lines, [1, 2]);
});

test('WH-710 #6b: unread row item/packing cut-off, carried packing, after different item, alone+unread, and packing mark on content line', () => {
  // 10. Empty row with its item box (particulars) individually cut off -> cutOff on item, NOT in headingItem.lines.
  const unreadItemCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[2].particulars'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(unreadItemCut.lines.length, 3);
  assert.equal(unreadItemCut.lines[2].item.value, null);
  assert.deepEqual(unreadItemCut.lines[2].item.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(unreadItemCut.headingItem?.lines, [0, 1]);

  // 11. Empty row with its packing box individually cut off -> cutOff on item, item empty, NOT in headingItem.lines.
  const unreadPackingCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[2].packing'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(unreadPackingCut.lines.length, 3);
  assert.equal(unreadPackingCut.lines[2].item.value, null);
  assert.deepEqual(unreadPackingCut.lines[2].item.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(unreadPackingCut.headingItem?.lines, [0, 1]);

  // 12. Empty row after a line with another packing -> carried packing gives notExact AND cutOff.
  const unreadAfterOtherPacking = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[3].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { quantity: '10' },
      { packing: '25 kg Crate', quantity: '20' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(unreadAfterOtherPacking.lines.length, 3);
  assert.equal(unreadAfterOtherPacking.lines[2].item.value, 'item-potato-25');
  assert.equal(unreadAfterOtherPacking.lines[2].item.read, null);
  assert.deepEqual(unreadAfterOtherPacking.lines[2].item.marks, [{ reason: 'notExact' }]);
  assert.deepEqual(unreadAfterOtherPacking.lines[2].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(unreadAfterOtherPacking.headingItem?.lines, [0]);

  // 13. Empty row after a different item -> item empty, cutOff preserved.
  const unreadAfterOtherItem = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[3].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(unreadAfterOtherItem.lines.length, 4);
  assert.equal(unreadAfterOtherItem.lines[3].item.value, null);
  assert.deepEqual(unreadAfterOtherItem.lines[3].quantity.marks, [{ reason: 'cutOff' }]);
  assert.deepEqual(unreadAfterOtherItem.headingItem?.lines, [0, 1]);

  // 14. An item alone in its row, then an empty cut-off row (2 rows) -> 2 lines, item empty on the second.
  const aloneThenUnread = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[1].quantity'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      {},
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(aloneThenUnread.lines.length, 2);
  assert.equal(aloneThenUnread.headingItem, null);
  assert.equal(aloneThenUnread.lines[0].item.value, 'item-potato-50');
  assert.equal(aloneThenUnread.lines[1].item.value, null);
  assert.deepEqual(aloneThenUnread.lines[1].quantity.marks, [{ reason: 'cutOff' }]);

  // 15. A line with content but no item whose packing box is individually cut off -> packing cutOff mark stands on item.
  const contentNoItemPackingCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[1].packing'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { quantity: '20' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
      { quantity: '8' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(contentNoItemPackingCut.lines.length, 4);
  assert.equal(contentNoItemPackingCut.headingItem?.value, 'item-potato-50');
  assert.deepEqual(contentNoItemPackingCut.headingItem?.marks, [{ reason: 'cutOff' }]);

  const afterOtherNoItemPackingCut = buildReading(makePage({
    page: { cut_off: true, cut_off_fields: ['lines[2].packing'] },
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag', quantity: '10' },
      { particulars: 'Onion', packing: '25 kg Crate', quantity: '5' },
      { quantity: '8' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(afterOtherNoItemPackingCut.lines.length, 3);
  assert.equal(afterOtherNoItemPackingCut.headingItem, null);
  assert.equal(afterOtherNoItemPackingCut.lines[2].item.value, null);
  assert.deepEqual(afterOtherNoItemPackingCut.lines[2].item.marks, [{ reason: 'cutOff' }]);
});

test('WH-710 #8: exact match sets read to null and API_CONTRACT wording matches checks.ts rules', () => {
  // Exact match on customer (only case/spaces/punctuation differ) -> read is null, no notExact mark.
  const exactCustomer = buildReading(makePage({
    header: { from: '  sample-farms!  ' },
  }), SAMPLE_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(exactCustomer.customer.value, 'cust-1');
  assert.equal(exactCustomer.customer.name, 'Sample Farms');
  assert.equal(exactCustomer.customer.read, null);
  assert.deepEqual(exactCustomer.customer.marks, []);

  // Exact match on carried packing line -> read is null, notExact mark stands.
  const exactCarried = buildReading(makePage({
    lines: [
      { particulars: 'Potato', packing: '50 kg Bag' },
      { packing: '25 kg Crate', quantity: '10' },
      { quantity: '20' },
    ],
  }), MULTI_PACK_LISTS, { today: '2026-12-22', numberUsed: false });
  assert.equal(exactCarried.headingItem, null);
  assert.equal(exactCarried.lines[2].item.value, 'item-potato-25');
  assert.equal(exactCarried.lines[2].item.read, null);
  assert.deepEqual(exactCarried.lines[2].item.marks, [{ reason: 'notExact' }]);
});

// ----- WH-809: the extra letter on the paper (spec register-number-letter.md, criteria 1, 2, 8, 9, 11, 12; server side) ---------------
const FACTS = { today: '2026-12-22', numberUsed: false };
const numberOf = (header, facts, page = {}) => buildReading(makePage({ header, page }), SAMPLE_LISTS, { ...FACTS, ...facts }).grnNumber;

test('WH-809: with no fill (no letter, another scheme, a database before the rule) the number is exactly as before', () => {
  for (const fill of [undefined, null]) {
    const facts = fill === undefined ? {} : { fill };
    assert.deepEqual(numberOf({ grn_prefix: 'AA', grn_number: '283' }, facts), { value: 'AA283', read: null, marks: [] });
    assert.deepEqual(numberOf({ grn_prefix: 'AA', grn_number: '283' }, { ...facts, numberUsed: true }), { value: 'AA283', read: null, marks: [{ reason: 'numberUsed' }] });
    assert.deepEqual(numberOf({ grn_prefix: 'AA', grn_number: field('283', true, 'faint ink') }, facts), { value: 'AA283', read: null, marks: [{ reason: 'hardToRead' }] });
    assert.deepEqual(numberOf({ grn_prefix: 'AA', grn_number: '283' }, { ...facts, numberUsed: true }, { cut_off_fields: ['grn_number'] }),
      { value: 'AA283', read: null, marks: [{ reason: 'numberUsed' }, { reason: 'cutOff' }] });
    assert.deepEqual(numberOf({ grn_prefix: 'A A', grn_number: '૨૮૩' }, facts), { value: 'AA283', read: null, marks: [] });
    assert.deepEqual(numberOf({}, facts), { value: null, read: null, marks: [] });
    assert.deepEqual(numberOf({ grn_number: '28 3 ?' }, facts), { value: null, read: '28 3 ?', marks: [{ reason: 'hardToRead' }] });
    assert.equal('onPage' in numberOf({ grn_prefix: 'AA', grn_number: '283' }, facts), false);
  }
});

test('WH-809: a changed number without a mark carries what the page says as onPage, never as read', () => {
  const number = numberOf({ grn_prefix: 'AA', grn_number: '283' }, { fill: { number: 'A0283', mark: false } });
  assert.deepEqual(number, { value: 'A0283', read: null, marks: [], onPage: 'AA283' });
});

test('WH-809: with any mark the filled number carries what the page says as read and no onPage', () => {
  const cases = [
    // The rule's own mark (a letter that is not the current one, 0, above the numbers per letter, the extra letter missing, anything else).
    [{ grn_prefix: 'AB', grn_number: '283' }, { fill: { number: 'B0283', mark: true } }, {}, { value: 'B0283', read: 'AB283', marks: [{ reason: 'hardToRead' }] }],
    [{ grn_prefix: 'A', grn_number: '283' }, { fill: { number: 'A0283', mark: true } }, {}, { value: 'A0283', read: 'A283', marks: [{ reason: 'hardToRead' }] }],
    // As read, marked: read is the same as value.
    [{ grn_number: '283' }, { fill: { number: '283', mark: true } }, {}, { value: '283', read: '283', marks: [{ reason: 'hardToRead' }] }],
    // "This GRN number is already used", about the number filled in.
    [{ grn_prefix: 'AA', grn_number: '283' }, { numberUsed: true, fill: { number: 'A0283', mark: false } }, {}, { value: 'A0283', read: 'AA283', marks: [{ reason: 'numberUsed' }] }],
    // The reader's own doubt, and a cut-off box: the number is changed the same way and keeps that mark.
    [{ grn_prefix: 'AA', grn_number: field('283', true, 'faint ink') }, { fill: { number: 'A0283', mark: false } }, {}, { value: 'A0283', read: 'AA283', marks: [{ reason: 'hardToRead' }] }],
    [{ grn_prefix: 'AA', grn_number: '283' }, { fill: { number: 'A0283', mark: false } }, { cut_off_fields: ['grn_number'] }, { value: 'A0283', read: 'AA283', marks: [{ reason: 'cutOff' }] }],
    // Two reasons for hardToRead give one mark; every mark at once keeps its order.
    [{ grn_prefix: 'AB', grn_number: field('283', true, 'smudged') }, { numberUsed: true, fill: { number: 'B0283', mark: true } }, { cut_off_fields: ['grn_number'] },
      { value: 'B0283', read: 'AB283', marks: [{ reason: 'numberUsed' }, { reason: 'cutOff' }, { reason: 'hardToRead' }] }],
  ];
  for (const [header, facts, page, expected] of cases) {
    const number = numberOf(header, facts, page);
    assert.deepEqual(number, expected, JSON.stringify(header));
    assert.equal('onPage' in number, false, JSON.stringify(header));
  }
});

test('WH-809: a number that could not be read stays as today whatever fill says', () => {
  assert.deepEqual(numberOf({ grn_number: '28 3 ?' }, { fill: { number: 'A0283', mark: false } }), { value: null, read: '28 3 ?', marks: [{ reason: 'hardToRead' }] });
  assert.deepEqual(numberOf({}, { fill: { number: 'A0283', mark: false } }), { value: null, read: null, marks: [] });
});

test('WH-809: no new reason: every mark of a filled number is one an app of today knows', () => {
  const known = new Set(['numberUsed', 'hardToRead', 'cutOff', 'fromNotes']);
  for (const fill of [{ number: 'A0283', mark: false }, { number: 'B0283', mark: true }]) {
    for (const numberUsed of [false, true]) {
      const number = numberOf({ grn_prefix: 'AA', grn_number: field('283', true, 'from notes beside it') }, { numberUsed, fill });
      for (const mark of number.marks) assert.ok(known.has(mark.reason), mark.reason);
      assert.deepEqual(Object.keys(number).sort(), ['marks', 'read', 'value']);
    }
  }
});
