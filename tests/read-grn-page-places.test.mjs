// WH-810: rack, floor and chamber of a register page by the facility's own rack lists (product spec grn-register-photo.md, section 3b,
// criteria 21 to 28, and after WH-810 rework 1 steps 8, 8a, 8b and 9 with criteria 28a and 28b). Fictional lists and lines only.
//
// The two Mediums of the High review, as Product ruled them (WH-810 card, 2026-12-23):
// M2 (step 8a): a label cut out of two or more letters with no number before it is filled and the line is marked ("SHELF 3", "BASEMENT").
// M1 (steps 8 and 8b): letters left in the floor's or chamber's box belong to the rack with no mark ("24 / G / C2"); only a number alone
// left there gets the mark ("31C / Base / 4"); with both lists empty nothing is marked.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildReading } from '../functions/read-grn-page/checks.ts';
import { placeDivider } from '../functions/read-grn-page/places.ts';
import { HEADER_FIELDS, LINE_FIELDS } from '../functions/read-grn-page/prompt.ts';

// The lists migration 131 starts a facility with.
const STARTING = { floor: ['BASE', 'F1', 'F2', 'F3', 'F4'], chamber: ['C4', 'C7', 'C2', 'Anti-Ch'] };
const ROOMS = { floor: ['Ground', 'Upper'], chamber: ['Room 1', 'Room 2'] };
const FACTS = { today: '2026-12-22', numberUsed: false };
const KNOWN_REASONS = new Set(['hardToRead', 'cutOff', 'fromNotes', 'struckOut', 'rackParts']);

const field = (value, doubt = false, reason = '') => ({ value, doubt, reason });
function pageWith(lines) {
  return {
    page: { is_register_page: true, grn_count_on_page: 1, cut_off: false, cut_off_fields: [], unreadable: false },
    header: Object.fromEntries(HEADER_FIELDS.map(key => [key, field('')])),
    lines: lines.map(([rack, floor, chamber]) => ({
      ...Object.fromEntries(LINE_FIELDS.map(key => [key, field('')])),
      particulars: field('Potato'), quantity: field('1'), rack: field(rack), floor: field(floor), chamber: field(chamber), struck_out: false,
    })),
  };
}
const lists = places => ({ customers: [], items: [{ id: 'item-potato', name: 'Potato', packing: '', weighed: false }], supervisors: [], places });
// The three values of one line as the app gets them.
function placeOf(places, rack, floor, chamber) {
  const line = buildReading(pageWith([[rack, floor, chamber]]), lists(places), FACTS).lines[0];
  return { rack: line.rack, floor: line.floor, chamber: line.chamber };
}
const plainValue = value => ({ value, read: null, marks: [] });
const filled = (rack, floor, chamber) => ({ rack: plainValue(rack), floor: plainValue(floor), chamber: plainValue(chamber) });
const marked = (read, rack, floor, chamber) => ({
  rack: { value: rack, read, marks: [{ reason: 'rackParts' }] }, floor: plainValue(floor), chamber: plainValue(chamber),
});

// ----- criteria 21 to 28, through buildReading ------------------------------------------------------------------------------------------

test('criterion 21: with the starting lists 12-3-AB-GAL, F1, C7 divide as today, F1 in any part or written with the rack', () => {
  assert.deepEqual(placeOf(STARTING, '12-3-AB-GAL', 'F1', 'C7'), filled('12-3-AB-GAL', 'F1', 'C7'));
  assert.deepEqual(placeOf(STARTING, '12-3-AB-GAL', 'C7', 'F1'), filled('12-3-AB-GAL', 'F1', 'C7'));
  assert.deepEqual(placeOf(STARTING, '12-3-AB-GALF1', '', 'C7'), filled('12-3-AB-GAL', 'F1', 'C7'));
  assert.deepEqual(placeOf(STARTING, 'C7', 'F1', '12-3-AB-GAL'), filled('12-3-AB-GAL', 'F1', 'C7'));
});

test('criterion 22: Anti-Ch in any capitals, spaces and hyphens gives the list\'s own spelling, no empty line', () => {
  for (const written of ['Anti-Ch', 'ANTI CH', 'anti-ch', 'antich', 'ANTI - CH']) {
    assert.deepEqual(placeOf(STARTING, '12', '', written), filled('12', null, 'Anti-Ch'), written);
  }
});

test('criterion 23: a facility with Ground/Upper and Room 1/Room 2 divides R12, upper, room 2 without a mark', () => {
  assert.deepEqual(placeOf(ROOMS, 'R12', 'upper', 'room 2'), filled('R12', 'Upper', 'Room 2'));
  assert.deepEqual(placeOf(ROOMS, 'R12', 'UPPER', 'ROOM2'), filled('R12', 'Upper', 'Room 2'));
  assert.deepEqual(placeOf(ROOMS, 'R12', 'Upper', 'Room-2'), filled('R12', 'Upper', 'Room 2'));
  // A starting label means nothing to this facility: F1 is no floor here.
  assert.equal(placeOf(ROOMS, 'R12', 'F1', 'room 2').floor.value, null);
});

test('criterion 24: BASC with the starting lists gives floor BASE and marks the line with what was read', () => {
  assert.deepEqual(placeOf(STARTING, '12', 'BASC', 'C7'), marked('12 / BASC / C7', '12', 'BASE', 'C7'));
  // One wrong letter in a longer label, also in another facility's list.
  assert.deepEqual(placeOf(ROOMS, 'R12', 'Upprr', 'Room 2'), marked('R12 / Upprr / Room 2', 'R12', 'Upper', 'Room 2'));
  assert.deepEqual(placeOf(STARTING, '12', '', 'Antl-Ch'), marked('12 / Antl-Ch', '12', null, 'Anti-Ch'));
});

test('criterion 25: F5 beside F1 to F4 is filled and marked; with F5 in the list the next reading has no mark', () => {
  assert.deepEqual(placeOf(STARTING, '12', 'F5', 'C7'), marked('12 / F5 / C7', '12', 'F5', 'C7'));
  assert.deepEqual(placeOf(STARTING, '12', 'F1', 'C9'), marked('12 / F1 / C9', '12', 'F1', 'C9'));
  // Never moved into the rack or dropped, in whichever part it stands.
  assert.deepEqual(placeOf(STARTING, '12', '', 'F5'), marked('12 / F5', '12', 'F5', null));
  const added = { ...STARTING, floor: [...STARTING.floor, 'F5'] };
  assert.deepEqual(placeOf(added, '12', 'F5', 'C7'), filled('12', 'F5', 'C7'));
});

test('criterion 26: two floors or two chambers leave the three empty, with the mark and what was read', () => {
  assert.deepEqual(placeOf(STARTING, '12', 'F1 F2', 'C7'), marked('12 / F1 F2 / C7', null, null, null));
  assert.deepEqual(placeOf(STARTING, '12', 'BASE F1', ''), marked('12 / BASE F1', null, null, null));
  assert.deepEqual(placeOf(STARTING, '12', 'F1', 'C7 C4'), marked('12 / F1 / C7 C4', null, null, null));
  assert.deepEqual(placeOf(STARTING, '12F1', 'F2', 'C7'), marked('12F1 / F2 / C7', null, null, null));
});

test('criterion 28: no new reason and no new key, so an app built before WH-810 opens the answer', () => {
  const lines = [['12', 'BASC', 'C7'], ['12', 'F5', 'C9'], ['12', 'F1 F2', 'C7'], ['24CF1', '', 'Anti Ch'], ['', '', ''], ['WEIRD!@#', 'F2', 'C2']];
  const reading = buildReading(pageWith(lines), lists(STARTING), FACTS);
  assert.equal(reading.lines.length, lines.length);
  for (const line of reading.lines) {
    for (const key of ['rack', 'floor', 'chamber']) {
      assert.deepEqual(Object.keys(line[key]).sort(), ['marks', 'read', 'value'], key);
      for (const mark of line[key].marks) {
        assert.ok(KNOWN_REASONS.has(mark.reason), mark.reason);
        assert.deepEqual(Object.keys(mark), ['reason']);
      }
    }
    // The mark stands once and only on the rack.
    assert.deepEqual(line.floor.marks, []);
    assert.deepEqual(line.chamber.marks, []);
  }
});

test('a reader\'s doubt on one part still gives rackParts with read null, the values kept (unchanged by WH-810)', () => {
  const page = pageWith([['24CF1', '', 'C7']]);
  page.lines[0].chamber = field('C7', true, 'smudged');
  const line = buildReading(page, lists(STARTING), FACTS).lines[0];
  assert.deepEqual(line.rack, { value: '24C', read: null, marks: [{ reason: 'rackParts' }] });
  assert.deepEqual(line.floor, plainValue('F1'));
  assert.deepEqual(line.chamber, plainValue('C7'));
});

// ----- placeDivider: the rules of section 3b and the Dev block of 2026-12-23 ---------------------------------------------------------

test('labels are searched longest first: ROOM 2 is not the floor ROOM and a 2', () => {
  const divide = placeDivider({ floor: ['ROOM'], chamber: ['ROOM 2'] });
  assert.deepEqual(divide('12', '', 'ROOM 2'), { rack: '12', floor: '', chamber: 'ROOM 2', unsure: false });
  assert.deepEqual(divide('12', 'ROOM', 'ROOM 2'), { rack: '12', floor: 'ROOM', chamber: 'ROOM 2', unsure: false });
  // The order of the lists does not decide it.
  assert.deepEqual(placeDivider({ floor: ['ROOM 2'], chamber: ['ROOM'] })('12', 'room 2', ''), { rack: '12', floor: 'ROOM 2', chamber: '', unsure: false });
});

test('any capitals, spaces and hyphens; Gujarati digits; the form gets the list\'s own spelling', () => {
  const divide = placeDivider(STARTING);
  for (const [floor, chamber] of [['f1', 'c7'], ['F 1', 'C 7'], ['F-1', 'C-7'], ['f 1', 'c 7'], ['F૧', 'C૭']]) {
    assert.deepEqual(divide('12', floor, chamber), { rack: '12', floor: 'F1', chamber: 'C7', unsure: false }, `${floor} ${chamber}`);
  }
  assert.deepEqual(placeDivider({ floor: ['Basement'], chamber: ['cold-1'] })('12', 'BASEMENT', 'COLD 1'),
    { rack: '12', floor: 'Basement', chamber: 'cold-1', unsure: false });
});

test('a label written together with the rack is found (24CF1, 24CF1C7, 12-F1-3)', () => {
  const divide = placeDivider(STARTING);
  assert.deepEqual(divide('24CF1', '', 'C7'), { rack: '24C', floor: 'F1', chamber: 'C7', unsure: false });
  assert.deepEqual(divide('24 C F1', '', 'C7'), { rack: '24C', floor: 'F1', chamber: 'C7', unsure: false });
  assert.deepEqual(divide('24CF1C7', '', ''), { rack: '24C', floor: 'F1', chamber: 'C7', unsure: false });
  assert.deepEqual(divide('F1', '', ''), { rack: '', floor: 'F1', chamber: '', unsure: false });
  // A hyphen stays only where more of the rack follows.
  assert.deepEqual(divide('12-F1-3', '', ''), { rack: '12-3', floor: 'F1', chamber: '', unsure: false });
});

test('the cases from the Dev block: 24F1C, BASEC, "24 / C F1 / C7", 24C-F1 (values only, see M1 and M2 above)', () => {
  const divide = placeDivider(STARTING);
  const values = place => place && { rack: place.rack, floor: place.floor, chamber: place.chamber };
  assert.deepEqual(values(divide('24F1C', '', '')), { rack: '24C', floor: 'F1', chamber: '' });
  assert.deepEqual(values(divide('BASEC', '', '')), { rack: 'C', floor: 'BASE', chamber: '' });
  assert.deepEqual(values(divide('24', 'C F1', 'C7')), { rack: '24C', floor: 'F1', chamber: 'C7' });
  // The hyphen between rack and label is dropped: today's rule gave "24C-".
  assert.deepEqual(divide('24C-F1', '', ''), { rack: '24C', floor: 'F1', chamber: '', unsure: false });
});

test('the same label with another number is filled and unsure (F5, C9, F10); F10 is never F1', () => {
  const divide = placeDivider(STARTING);
  assert.deepEqual(divide('12', 'F5', 'C9'), { rack: '12', floor: 'F5', chamber: 'C9', unsure: true });
  assert.deepEqual(divide('12', 'C9', ''), { rack: '12', floor: '', chamber: 'C9', unsure: true });
  assert.deepEqual(divide('12', 'F10', 'C7'), { rack: '12', floor: 'F10', chamber: 'C7', unsure: true });
  assert.deepEqual(divide('24F10', '', ''), { rack: '24', floor: 'F10', chamber: '', unsure: true });
  // A label with its own number exactly is sure.
  assert.deepEqual(divide('12', 'F4', 'C2'), { rack: '12', floor: 'F4', chamber: 'C2', unsure: false });
});

test('one wrong letter counts only when no other label is as near', () => {
  assert.deepEqual(placeDivider(STARTING)('12', 'BADE', 'C7'), { rack: '12', floor: 'BASE', chamber: 'C7', unsure: true });
  // BASC is as near to BASS as to BASE: it is neither.
  const two = placeDivider({ floor: ['BASE', 'BASS'], chamber: [] })('12', 'BASC', '');
  assert.equal(two.floor, '');
  assert.equal(two.chamber, '');
});

test('both lists empty: nothing is a floor or a chamber (values only, see M1 above)', () => {
  const divide = placeDivider({ floor: [], chamber: [] });
  const place = divide('24', 'F1', 'C7');
  assert.deepEqual([place.rack, place.floor, place.chamber], ['24F1C7', '', '']);
  assert.deepEqual(divide('', '', ''), { rack: '', floor: '', chamber: '', unsure: false });
});

test('a one-character or digits-only label counts only as a piece of its own', () => {
  const divide = placeDivider({ floor: ['A'], chamber: ['12'] });
  assert.deepEqual(divide('24A', '', ''), { rack: '24A', floor: '', chamber: '', unsure: false });
  assert.deepEqual(divide('12A', '', ''), { rack: '12A', floor: '', chamber: '', unsure: false });
  assert.deepEqual(divide('241', '', ''), { rack: '241', floor: '', chamber: '', unsure: false });
  // Alone in the rack's part it is the rack.
  assert.deepEqual(divide('12', '', ''), { rack: '12', floor: '', chamber: '', unsure: false });
  assert.deepEqual(divide('A', '', ''), { rack: 'A', floor: '', chamber: '', unsure: false });
  // As a piece of its own in another part it is the label.
  assert.deepEqual(divide('24', 'A', '12'), { rack: '24', floor: 'A', chamber: '12', unsure: false });
  assert.deepEqual(divide('24 A', '', ''), { rack: '24', floor: 'A', chamber: '', unsure: false });
});

test('a label under 4 letters gets the wrong-letter rule only where it fills its own part', () => {
  const divide = placeDivider({ floor: ['UP', 'GF'], chamber: ['AC'] });
  assert.deepEqual(divide('12', 'UQ', ''), { rack: '12', floor: 'UP', chamber: '', unsure: true });
  assert.deepEqual(divide('12', '', 'AD'), { rack: '12', floor: '', chamber: 'AC', unsure: true });
  assert.deepEqual(divide('12UQ', '', ''), { rack: '12UQ', floor: '', chamber: '', unsure: false });
  // Nor is a short label a part of a longer word.
  assert.deepEqual(divide('UPPER', '', ''), { rack: 'UPPER', floor: '', chamber: '', unsure: false });
  assert.deepEqual(divide('12 UP', '', 'AC'), { rack: '12', floor: 'UP', chamber: 'AC', unsure: false });
});

test('Gujarati labels, with Gujarati or 0-9 digits', () => {
  const divide = placeDivider({ floor: ['ભોંયરું', 'માળ 1'], chamber: ['ઓરડો 2'] });
  assert.deepEqual(divide('12', 'ભોંયરું', 'ઓરડો ૨'), { rack: '12', floor: 'ભોંયરું', chamber: 'ઓરડો 2', unsure: false });
  assert.deepEqual(divide('12', 'માળ ૧', 'ઓરડો 2'), { rack: '12', floor: 'માળ 1', chamber: 'ઓરડો 2', unsure: false });
  assert.deepEqual(divide('12', 'માળ 3', ''), { rack: '12', floor: 'માળ 3', chamber: '', unsure: true });
});

// ----- WH-810 rework 1: steps 8, 8a, 8b, 9 and criteria 28a, 28b -------------------------------------------------------------------------

// The floor, the mark and what was read, through buildReading; the rack left out where the spec does not say what it holds.
const floorAndMark = place => ({ floor: place.floor.value, read: place.rack.read, marks: place.rack.marks });

test('criterion 28a: a label cut out of a word with no number before it is filled and the line is marked (step 8a)', () => {
  assert.deepEqual(floorAndMark(placeOf({ floor: ['F3'], chamber: [] }, 'SHELF 3', '', '')),
    { floor: 'F3', read: 'SHELF 3', marks: [{ reason: 'rackParts' }] });
  assert.deepEqual(floorAndMark(placeOf(STARTING, 'SHELF 3', '', '')), { floor: 'F3', read: 'SHELF 3', marks: [{ reason: 'rackParts' }] });
  assert.deepEqual(floorAndMark(placeOf({ floor: ['BASE'], chamber: [] }, 'BASEMENT', '', '')),
    { floor: 'BASE', read: 'BASEMENT', marks: [{ reason: 'rackParts' }] });
  assert.deepEqual(floorAndMark(placeOf(STARTING, '12', 'BASEMENT', '')), { floor: 'BASE', read: '12 / BASEMENT', marks: [{ reason: 'rackParts' }] });
  // Two letters after the label, no number before it (Dev's block): marked too.
  assert.deepEqual(floorAndMark(placeOf(STARTING, 'BASEGAL', '', '')), { floor: 'BASE', read: 'BASEGAL', marks: [{ reason: 'rackParts' }] });
});

test('criterion 28a: a number before the label, or one letter beside it, is written with the rack: no mark', () => {
  assert.deepEqual(placeOf(STARTING, '24CF1', '', 'C7'), filled('24C', 'F1', 'C7'));
  assert.deepEqual(placeOf(STARTING, '11CDF1', '', ''), filled('11CD', 'F1', null));
  assert.deepEqual(placeOf(STARTING, '20ABASE', '', ''), filled('20A', 'BASE', null));
  assert.deepEqual(placeOf(STARTING, '12', 'CF1', ''), filled('12C', 'F1', null));
  const divide = placeDivider(STARTING);
  assert.deepEqual(divide('BASEC', '', ''), { rack: 'C', floor: 'BASE', chamber: '', unsure: false });
  assert.deepEqual(divide('F1GAL', '', ''), { rack: 'GAL', floor: 'F1', chamber: '', unsure: false });
  assert.deepEqual(divide('24BASEMENT', '', ''), { rack: '24MENT', floor: 'BASE', chamber: '', unsure: false });
  // F3 alone in its own box beside a word rack is no cut: no mark.
  assert.deepEqual(divide('SHELF', 'F3', ''), { rack: 'SHELF', floor: 'F3', chamber: '', unsure: false });
});

test('criterion 28b: a number alone in the floor\'s or chamber\'s box is joined to the rack and marked (step 8b)', () => {
  assert.deepEqual(placeOf(STARTING, '31C', 'Base', '4'), marked('31C / Base / 4', '31C4', 'BASE', null));
  assert.deepEqual(placeOf(STARTING, '12', '4', 'C7'), marked('12 / 4 / C7', '124', null, 'C7'));
  const divide = placeDivider(STARTING);
  // Also after a label was cut out of that box, and for a number alone there with the rack empty.
  assert.deepEqual(divide('24', 'F1 4', ''), { rack: '244', floor: 'F1', chamber: '', unsure: true });
  assert.deepEqual(divide('', '24', ''), { rack: '24', floor: '', chamber: '', unsure: true });
  // A rack written with its label in the floor's box is not a number alone.
  assert.deepEqual(divide('', '24F1', ''), { rack: '24', floor: 'F1', chamber: '', unsure: false });
});

test('criterion 28b and step 8: letters left in the floor\'s or chamber\'s box belong to the rack with no mark', () => {
  assert.deepEqual(placeOf(STARTING, '24', 'F1', 'A'), filled('24A', 'F1', null));
  assert.deepEqual(placeOf(STARTING, '24', 'G', 'C2'), filled('24G', null, 'C2'));
  assert.deepEqual(placeOf(STARTING, '24', 'GAL', 'C2'), filled('24GAL', null, 'C2'));
});

test('step 8: with both lists empty everything is the rack and nothing is marked, also a number alone in a box', () => {
  const empty = { floor: [], chamber: [] };
  assert.deepEqual(placeOf(empty, '24', '4', ''), filled('244', null, null));
  assert.deepEqual(placeOf(empty, '24', 'F1', 'C7'), filled('24F1C7', null, null));
  assert.deepEqual(placeOf(empty, '24', 'G', 'C2'), filled('24GC2', null, null));
});

test('step 9: a rack never ends in a hyphen (12- with F1 and C2 gives 12; 20B-BASC gives 20B)', () => {
  assert.deepEqual(placeOf(STARTING, '12-', 'F1', 'C2'), filled('12', 'F1', 'C2'));
  assert.deepEqual(placeOf(STARTING, '12 -', 'F1', ''), filled('12', 'F1', null));
  const divide = placeDivider(STARTING);
  assert.deepEqual(divide('24-C-', 'F1', ''), { rack: '24-C', floor: 'F1', chamber: '', unsure: false });
  // BASC is the one wrong letter of step 2, so the line is marked; the joining hyphen goes.
  assert.deepEqual(divide('20B-BASC', '', ''), { rack: '20B', floor: 'BASE', chamber: '', unsure: true });
});

test('step 2: BASC as near to BASE as to BASS is neither, stays in the rack as read, and the line is marked', () => {
  const two = { floor: ['BASE', 'BASS'], chamber: [] };
  assert.deepEqual(placeOf(two, '12', 'BASC', ''), marked('12 / BASC', '12BASC', null, null));
  const divide = placeDivider(two);
  assert.deepEqual(divide('BASC', '', ''), { rack: 'BASC', floor: '', chamber: '', unsure: true });
  // E2 in the floor's box is as near to F2 as to C2.
  assert.deepEqual(placeDivider(STARTING)('12', 'E2', ''), { rack: '12E2', floor: '', chamber: '', unsure: true });
  // With only one of them listed, BASC is that one.
  assert.deepEqual(placeDivider({ floor: ['BASS'], chamber: [] })('12', 'BASC', ''), { rack: '12', floor: 'BASS', chamber: '', unsure: true });
});
