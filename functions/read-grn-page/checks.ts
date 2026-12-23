import { type Field, type Line, type Page, FROM_NOTES } from './prompt.ts';
import { type Choice, type Entry, type Match, matchName, MAX_CHOICES, plainDigits, sameText } from './names.ts';
import { type DividePlace, placeDivider, type PlaceLabels } from './places.ts';

// From what the reader answered to what the app fills in: which box of the paper fills which field (product spec 3a), the server's own
// checks, and the marks. Pure functions: nothing here reads the database or the clock.
//
// The reader's own words about a doubt are never passed on. They become one of four reasons: hardToRead, cutOff, fromNotes, struckOut;
// for rack, floor and chamber rackParts takes the place of hardToRead (placeValues).

export type Reason = 'hardToRead' | 'cutOff' | 'notExact' | 'date' | 'vehicle' | 'numberUsed' | 'noWeight' | 'rackParts' | 'struckOut'
  | 'severalMatches' | 'notInList' | 'twoNames' | 'fromNotes' | 'wholeKg';
export type Mark = { reason: Reason; readings?: { label: 'From' | 'Name'; text: string }[] };
export type Value<T = string> = { value: T | null; read: string | null; marks: Mark[] };
export type Named = Value & { name: string | null; choices: Choice[] };
export type ReadLine = {
  item: Named; quantity: Value<number>; weight: Value<number>; rack: Value; floor: Value; chamber: Value; mark: Value; marks: Mark[];
};
/** `onPage`: what the page says, for a number that was changed on purpose and has no mark (see filledNumber). Not there otherwise. */
export type GrnNumber = Value & { onPage?: string };
export type Reading = {
  grnNumber: GrnNumber; date: Value; vehicle: Value; remarks: Value;
  customer: Named; sender: Named; supervisor: Named;
  hasThrough: boolean;
  headingItem: null | (Named & { lines: number[] });
  lines: ReadLine[];
  pageTotal: null | { total: number; sum: number; matches: boolean };
};
export type Lists = { customers: Entry[]; items: Entry[]; supervisors: Entry[]; places: PlaceLabels };
/** `fill`: the facility's own number for the one read, where its paper prints an extra letter (WH-809). `numberUsed` is about the number filled in. */
export type Facts = { today: string; numberUsed: boolean; fill?: { number: string; mark: boolean } | null };

const textOf = (field: Field): string => field.value.replace(/\s+/g, ' ').trim();
const isBlank = (field: Field): boolean => textOf(field) === '';
const marksOf = (...reasons: (Reason | false)[]): Mark[] => [...new Set(reasons)].filter(reason => reason !== false).map(reason => ({ reason }));

const STRUCK = /struck|strike|cross(?:ed)? (?:out|through)|scratched/i;
const CUT = /cut[ -]?off|edge of/i;
const isStruck = (field: Field): boolean => field.doubt && STRUCK.test(field.reason);

// The reader's doubt about one value, as a reason of ours. `lineStruck`: the line already says that it may be struck out.
function doubt(field: Field, isCut: boolean, lineStruck = false): Reason | false {
  if (field.doubt && field.reason.toLowerCase().includes(FROM_NOTES)) return 'fromNotes';
  if (isCut || (field.doubt && CUT.test(field.reason))) return 'cutOff';
  return field.doubt && !(lineStruck && isStruck(field)) && 'hardToRead';
}

// The box is cut off and nothing else is said about it: a doubt of the reader's, if there is one, is about that alone. Words about how the
// writing looks, or how much of it can be read, say that something is written there; "partly cut off" does not.
const WRITTEN = /(?:hard|difficult) to read|legible|readable|overwritten|ambiguous|faint|faded|unclear|not clear|smudg|smear|blur|scribbl|part(?:ial| of (?:a|the)) (?:name|word|text|letter|writing)/i;
const isOnlyCut = (field: Field, isCut: boolean): boolean => doubt(field, isCut) === 'cutOff'
  && (!field.doubt || (CUT.test(field.reason) && !STRUCK.test(field.reason) && !WRITTEN.test(field.reason)));

// The boxes the reader named as cut off: a header key, a line's column for every line, or one line's box ("lines[2].rack").
function cutBoxes(keys: string[]): (key: string, line?: number) => boolean {
  const cut = new Set(keys.map(key => key.trim().replace(/^(?:header|lines)\./, '').replace(/^lines\[\]\./, '')));
  return (key, line) => cut.has(key) || (line !== undefined && cut.has(`lines[${line}].${key}`));
}

const asWritten = (field: Field, isCut: boolean, lineStruck = false): Value => (
  { value: textOf(field) || null, read: null, marks: marksOf(doubt(field, isCut, lineStruck)) });

// ----- numbers --------------------------------------------------------------------------------------------------------------------------
// Without thousands commas, spaces, the unit and decimals that are all zero.
const plainNumber = (text: string): string => plainDigits(text).trim().replace(/\s*(?:kgs?|bags?|nos|pcs|pkgs?)\.?$/i, '').replace(/[,\s]/g, '').replace(/\.0*$/, '');
/** A whole number above 0, with or without thousands commas and a unit; null for anything else. */
export function wholeNumber(text: string): number | null {
  const plain = plainNumber(text);
  if (!/^\d{1,9}$/.test(plain)) return null;
  return Number(plain) || null;
}
// `decimals`: the reason for a clear number that is not whole (52.5); anything else that is no whole number is hard to read.
function numberValue(field: Field, isCut: boolean, lineStruck: boolean, decimals: Reason = 'hardToRead'): Value<number> {
  const text = textOf(field);
  const value = wholeNumber(text);
  if (text === '' || value !== null) return { value, read: null, marks: marksOf(doubt(field, isCut, lineStruck)) };
  return { value, read: text, marks: marksOf(doubt(field, isCut, lineStruck), /^\d{1,9}\.\d+$/.test(plainNumber(text)) ? decimals : 'hardToRead') };
}

// ----- the header -----------------------------------------------------------------------------------------------------------------------
/** The number as it stands on the page: the printed prefix and the written number, in capitals, without spaces. */
export function grnNumber({ header, page }: Page): Value {
  const cut = cutBoxes(page.cut_off_fields);
  const plain = (field: Field) => plainDigits(field.value).toUpperCase().replace(/\s+/g, '');
  const number = plain(header.grn_number);
  const marks = [doubt(header.grn_number, cut('grn_number')), number !== '' && doubt(header.grn_prefix, cut('grn_prefix'))];
  if (number === '') return { value: null, read: null, marks: marksOf(...marks) };
  // The label itself ("G.R.N. No.") is not a prefix.
  const prefix = plain(header.grn_prefix).replace(/[^A-Z0-9/-]/g, '').replace(/^(?:GRN)?NO$/, '');
  const value = /[^0-9]/.test(prefix) && number.startsWith(prefix) ? number : prefix + number;
  if (/^[A-Z0-9/-]{1,20}$/.test(value)) return { value, read: null, marks: marksOf(...marks) };
  return { value: null, read: `${textOf(header.grn_prefix)} ${textOf(header.grn_number)}`.trim(), marks: marksOf(...marks, 'hardToRead') };
}

// The number as it is filled in. Where the paper prints an extra letter before the facility's numbers the database has worked out the number
// (warehouse_security.grn_number_from_paper), and what the page says goes with it: as `read` with any mark, as `onPage` without one.
function filledNumber(asRead: Value, { numberUsed, fill }: Facts): GrnNumber {
  const marks = marksOf(numberUsed && 'numberUsed', ...asRead.marks.map(mark => mark.reason), fill?.mark === true && 'hardToRead');
  if (!fill || asRead.value === null) return { ...asRead, marks };
  if (marks.length > 0) return { value: fill.number, read: asRead.value, marks };
  return { value: fill.number, read: null, marks, onPage: asRead.value };
}

const dayBefore = (day: string): string => new Date(Date.parse(`${day}T00:00:00Z`) - 86400000).toISOString().slice(0, 10);

function dateValue({ header, page }: Page, today: string): Value {
  const cut = cutBoxes(page.cut_off_fields);
  const parts = [header.date_day, header.date_month, header.date_year];
  const doubts = [doubt(header.date_day, cut('date_day')), doubt(header.date_month, cut('date_month')), doubt(header.date_year, cut('date_year'))];
  // "20" is printed before the year: on its own it is an empty box.
  if (isBlank(parts[0]) && isBlank(parts[1]) && ['', '20'].includes(plainDigits(textOf(parts[2])))) return { value: null, read: null, marks: marksOf(...doubts) };
  const [day, month, year] = parts.map(part => wholeNumber(textOf(part)) ?? 0);
  const full = year < 100 && year > 0 ? 2000 + year : year;
  const time = new Date(Date.UTC(full, month - 1, day));
  if (full < 2000 || full > 2099 || time.getUTCMonth() !== month - 1 || time.getUTCDate() !== day) {
    return { value: null, read: parts.map(textOf).join('/'), marks: marksOf('date', ...doubts) };
  }
  const value = time.toISOString().slice(0, 10);
  return { value, read: null, marks: marksOf(value !== today && value !== dayBefore(today) && 'date', ...doubts) };
}

// An Indian registration: state, district, series, four digits; or the BH series.
const STATE = 'A[NPRS]|BR|C[GH]|D[DLN]|G[AJ]|H[PR]|J[HK]|K[AL]|L[AD]|M[HLNPZ]|NL|O[DR]|P[BY]|RJ|SK|T[GNRS]|U[AKP]|WB';
const VEHICLE = new RegExp(`^(?:(?:${STATE})\\d{1,2}[A-Z]{0,3}\\d{4}|\\d{2}BH\\d{4}[A-Z]{1,2})$`);

function vehicleValue(field: Field, isCut: boolean): Value {
  const text = textOf(field);
  if (text === '') return asWritten(field, isCut);
  const plain = plainDigits(text).toUpperCase().replace(/[\s.\-/]+/g, '');
  const usable = /^[A-Z0-9]{1,20}$/.test(plain);
  return { value: usable ? plain : null, read: usable ? null : text, marks: marksOf(!VEHICLE.test(plain) && 'vehicle', doubt(field, isCut)) };
}

// ----- names ----------------------------------------------------------------------------------------------------------------------------
const noName = (marks: Mark[] = []): Named => ({ value: null, name: null, read: null, choices: [], marks });

function namedValue(match: Match, read: string, ...doubts: (Reason | false)[]): Named {
  if (match.entry) {
    const { id, name } = match.entry;
    return { value: id, name, read: match.exact ? null : read, choices: [], marks: marksOf(!match.exact && 'notExact', ...doubts) };
  }
  return { value: null, name: null, read, choices: match.choices, marks: marksOf(match.several ? 'severalMatches' : 'notInList', ...doubts) };
}

function person(field: Field, isCut: boolean, list: Entry[]): Named {
  const text = textOf(field);
  return text === '' ? noName(marksOf(doubt(field, isCut))) : namedValue(matchName(text, list), text, doubt(field, isCut));
}

// The customer stands on "From" or on "Name". With both filled in it is the one that clearly is a customer, and only if one is.
function customerValue({ header, page }: Page, customers: Entry[]): Named {
  const cut = cutBoxes(page.cut_off_fields);
  const from = textOf(header.from), name = textOf(header.name);
  if (name === '' && from === '') return noName(marksOf(doubt(header.from, cut('from')), doubt(header.name, cut('name'))));
  if (name === '') return person(header.from, cut('from'), customers);
  if (from === '') return person(header.name, cut('name'), customers);
  // Both say the same: a doubt about either is a doubt about the customer.
  if (sameText(from, name)) return namedValue(matchName(name, customers), name, doubt(header.name, cut('name')), doubt(header.from, cut('from')));
  const byFrom = matchName(from, customers), byName = matchName(name, customers);
  if (byFrom.entry && (!byName.entry || (byName.entry.id === byFrom.entry.id && !byName.exact))) return namedValue(byFrom, from, doubt(header.from, cut('from')));
  if (byName.entry && (!byFrom.entry || byName.entry.id === byFrom.entry.id)) return namedValue(byName, name, doubt(header.name, cut('name')));
  const both = [byFrom, byName].flatMap(match => (match.entry ? [{ id: match.entry.id, name: match.entry.name }] : match.choices));
  return {
    ...noName([{ reason: 'twoNames', readings: [{ label: 'From', text: from }, { label: 'Name', text: name }] },
      ...marksOf(doubt(header.from, cut('from')), doubt(header.name, cut('name')))]),
    choices: both.filter((choice, index) => both.findIndex(other => other.id === choice.id) === index).slice(0, MAX_CHOICES),
  };
}

// ----- the lines ------------------------------------------------------------------------------------------------------------------------
// `cutHere`: the box is named as cut off for this row by itself, not with its whole column. `unread`: nothing was read in the row, it is
// here only because such a box may have something in it.
type Row = { line: Line; cut: (key: string) => boolean; cutHere: (key: string) => boolean; struck: boolean; unread: boolean };

function placeValues({ line, cut, struck }: Row, divide: DividePlace): Pick<ReadLine, 'rack' | 'floor' | 'chamber'> {
  const doubts = {
    rack: doubt(line.rack, cut('rack'), struck), floor: doubt(line.floor, cut('floor'), struck), chamber: doubt(line.chamber, cut('chamber'), struck),
  };
  const written = [textOf(line.rack), textOf(line.floor), textOf(line.chamber)] as const;
  const place = divide(...written);
  // The three stand in one box of the paper: a line gets one mark for them, on the rack, whichever of them is doubtful. What is cut off or
  // stands in the remarks is said where it is. What was read is given with it, unless the only doubt is the reader's own.
  const divided = place !== null && !place.unsure;
  const part = (key: 'rack' | 'floor' | 'chamber', together: Reason | false = false): Value => (
    { value: place?.[key] || null, read: null, marks: marksOf(together, doubts[key] !== 'hardToRead' && doubts[key]) });
  const rack = part('rack', (!divided || Object.values(doubts).includes('hardToRead')) && 'rackParts');
  return { rack: divided ? rack : { ...rack, read: written.filter(text => text !== '').join(' / ') }, floor: part('floor'), chamber: part('chamber') };
}

const PLACE_AND_AMOUNT = ['quantity', 'approx_wt_kg', 'rack', 'floor', 'chamber', 'party_mark'] as const;
const FILLING = ['particulars', 'packing', ...PLACE_AND_AMOUNT] as const;
// One value struck out and written again is a corrected value; the line itself is in question when the reader says so, or of two values.
const mayBeStruck = (line: Line): boolean => {
  const struck = FILLING.filter(key => isStruck(line[key]));
  return struck.length > 1 || struck.some(key => /\b(?:line|row|entry|entire|whole)\b/i.test(line[key].reason));
};
const itemText = (name: string, packing: string): string => (packing === '' ? name : `${name} · ${packing}`);
const firstText = (texts: string[]): string => texts.find(text => text !== '') ?? '';

// Many lines of a page name the same item: each is looked up once.
type FindItem = (name: string, packing: string) => Match;
function itemFinder(items: Entry[]): FindItem {
  const found = new Map<string, Match>();
  return (name, packing) => {
    const key = JSON.stringify([name, packing]);
    const match = found.get(key) ?? matchName(name, items, packing);
    found.set(key, match);
    return match;
  };
}

// `carried`: the packing is that of a line above, so an item that is found is not written exactly like this on the line itself.
function itemValue(rows: Row[], name: string, packing: string, find: FindItem, carried = false): { item: Named; entry: Entry | null } {
  const match = find(name, packing);
  const doubts = rows.flatMap(({ line, cut, struck }) => [doubt(line.particulars, cut('particulars'), struck), doubt(line.packing, cut('packing'), struck)]);
  return { item: namedValue(match, itemText(name, packing), carried && match.entry !== null && 'notExact', ...doubts), entry: match.entry };
}

// An item written at the top of the page holds for the lines under it whose own box is blank, down to the first line that names a
// different item: what a blank box after that one means is not certain, so it stays empty. A line that names the same item again belongs to
// the group. A packing makes another item of the list, so a line with another packing is matched on its own; the lines under it that write no
// packing have that same item, with a mark, until another packing is written (product spec, step 10). There is no heading item when no
// blank line has the item of the top.
// An unread row says nothing about the others: all this is found without it. It then has the item of the row above it, as a blank line has,
// but only where other blank lines show that the item of the top holds for them, and not when its own item or packing box is cut off.
function linesAndHeading(page: Row[], items: Entry[], divide: DividePlace): Pick<Reading, 'lines' | 'headingItem'> {
  const all = page.filter(row => !row.unread);
  const find = itemFinder(items);
  const nameOf = (row: Row) => textOf(row.line.particulars);
  const packingOf = (row: Row) => textOf(row.line.packing);
  const name = all.length > 0 ? nameOf(all[0]) : '';
  const other = all.findIndex(row => nameOf(row) !== '' && !sameText(nameOf(row), name));
  const group = name === '' ? [] : all.slice(0, other === -1 ? all.length : other);
  const under = group.some(row => nameOf(row) === '') ? group.length : 0;
  // The item alone in its row. A box that could not be read, or is cut off in this row by itself, may have something in it.
  const alone = under > 0 && !all[0].struck && PLACE_AND_AMOUNT.every(key => (
    isBlank(all[0].line[key]) && !all[0].line[key].doubt && !all[0].cutHere(key)));
  // The heading's packing is the first one written, before a further line names the item with its own.
  const again = group.findIndex((row, index) => index > (alone ? 1 : 0) && nameOf(row) !== '');
  const packing = firstText(group.slice(0, again === -1 ? under : again).map(packingOf));
  // A blank packing is the one of the line right above.
  let above = packing;
  const packings = all.map((row, index) => {
    if (index === 0 || index >= under) return packingOf(row);
    above = packingOf(row) || above;
    return above;
  });
  const covered = group.flatMap((_, index) => (index === 0 || sameText(packings[index], packing) ? [index] : []));
  const heading = covered.some(index => nameOf(all[index]) === '') ? itemValue(covered.map(index => all[index]), name, packing, find) : null;
  // The item alone in its row is not a line of its own when it is the heading of others. Otherwise it stays, so that nothing written is lost.
  const left = heading && alone ? all[0] : null;

  const lines: ReadLine[] = [], underHeading: number[] = [];
  let index = -1; // in `all`: the row itself, for an unread row the one above it
  for (const row of page) {
    const { line, cut, cutHere, struck, unread } = row;
    if (!unread) index++;
    if (row === left) continue;
    const known = !unread || (index >= 0 && index < under && !cut('particulars') && !cut('packing'));
    let item = noName(marksOf(doubt(line.particulars, cut('particulars'), struck), cutHere('packing') && 'cutOff'));
    let entry: Entry | null = null;
    if (heading && known && covered.includes(index)) {
      entry = heading.entry;
      item = { ...noName(), value: heading.item.value, name: heading.item.name };
      underHeading.push(lines.length);
    } else if (known) {
      const own = nameOf(row) || (index < under ? name : '');
      const carried = unread || (!covered.includes(index) && packings[index] !== packingOf(row));
      if (own !== '') ({ item, entry } = itemValue([row], own, packings[index], find, carried));
    }
    let weight = numberValue(line.approx_wt_kg, cut('approx_wt_kg'), struck, 'wholeKg');
    if (entry?.weighed === false && !isBlank(line.approx_wt_kg)) {
      weight = { value: null, read: textOf(line.approx_wt_kg), marks: marksOf('noWeight', doubt(line.approx_wt_kg, cut('approx_wt_kg'), struck)) };
    }
    lines.push({
      item, quantity: numberValue(line.quantity, cut('quantity'), struck), weight, ...placeValues(row, divide),
      mark: asWritten(line.party_mark, cut('party_mark'), struck),
      marks: marksOf(struck && 'struckOut'),
    });
  }
  return { lines, headingItem: heading && { ...heading.item, lines: underHeading } };
}

// ----- the whole page -------------------------------------------------------------------------------------------------------------------
export function buildReading(answer: Page, lists: Lists, facts: Facts): Reading {
  const { header, page } = answer;
  const cut = cutBoxes(page.cut_off_fields);
  // A column named row by row is cut off as a whole only when every row of the page is named, those left out below too. Two rows are not
  // enough: a corner that is cut off looks the same.
  const named = (key: string, index: number) => cut(`lines[${index}].${key}`);
  const wholeColumn = (key: string) => answer.lines.length > 2 && answer.lines.every((_, index) => named(key, index));
  // Struck-out rows and rows with nothing in them are left out, but not a row with a box cut off by itself. A row's place on the page is
  // kept for the boxes named as cut off.
  const rows: Row[] = answer.lines.map((line, index) => ({
    line, cut: (key: string) => cut(key, index), cutHere: (key: string) => named(key, index) && !wholeColumn(key), struck: mayBeStruck(line),
    unread: FILLING.every(key => isBlank(line[key]) && !line[key].doubt),
  })).filter(({ line, unread, cutHere }) => !line.struck_out && (!unread || FILLING.some(cutHere)));
  const { lines, headingItem } = linesAndHeading(rows, lists.items, placeDivider(lists.places));
  const total = wholeNumber(textOf(header.page_total));
  const sender = person(header.through, cut('through'), lists.customers);
  const sum = lines.reduce((all, line) => all + (line.quantity.value ?? 0), 0);
  return {
    grnNumber: filledNumber(grnNumber(answer), facts),
    date: dateValue(answer, facts.today),
    vehicle: vehicleValue(header.truck_no, cut('truck_no')),
    remarks: asWritten(header.remarks, cut('remarks')),
    customer: customerValue(answer, lists.customers),
    sender,
    supervisor: person(header.supervised_by, cut('supervised_by'), lists.supervisors),
    // Something may stand there that could not be read: then the sender is not taken from the customer either. A blank box that is only cut
    // off is taken as blank; the mark on the sender says that the hidden part may hold a name (product spec, step 8).
    hasThrough: !isBlank(header.through) || (sender.marks.length > 0 && !isOnlyCut(header.through, cut('through'))),
    headingItem,
    lines,
    pageTotal: total === null ? null : { total, sum, matches: total === sum },
  };
}
