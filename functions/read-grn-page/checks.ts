import { type Field, type Line, type Page, FROM_NOTES } from './prompt.ts';
import { type Choice, type Entry, type Match, matchName, MAX_CHOICES, plainDigits, sameText } from './names.ts';

// From what the reader answered to what the app fills in: which box of the paper fills which field (product spec 3a), the server's own
// checks, and the marks. Pure functions: nothing here reads the database or the clock.
//
// The reader's own words about a doubt are never passed on. They become one of four reasons: hardToRead, cutOff, fromNotes, struckOut.

export type Reason = 'hardToRead' | 'cutOff' | 'notExact' | 'date' | 'vehicle' | 'numberUsed' | 'noWeight' | 'rackParts' | 'struckOut'
  | 'severalMatches' | 'notInList' | 'twoNames' | 'fromNotes';
export type Mark = { reason: Reason; readings?: { label: 'From' | 'Name'; text: string }[] };
export type Value<T = string> = { value: T | null; read: string | null; marks: Mark[] };
export type Named = Value & { name: string | null; choices: Choice[] };
export type ReadLine = {
  item: Named; quantity: Value<number>; weight: Value<number>; rack: Value; floor: Value; chamber: Value; mark: Value; marks: Mark[];
};
export type Reading = {
  grnNumber: Value; date: Value; vehicle: Value; remarks: Value;
  customer: Named; sender: Named; supervisor: Named;
  hasThrough: boolean;
  headingItem: null | (Named & { lines: number[] });
  lines: ReadLine[];
  pageTotal: null | { total: number; sum: number; matches: boolean };
};
export type Lists = { customers: Entry[]; items: Entry[]; supervisors: Entry[] };
export type Facts = { today: string; numberUsed: boolean };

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

// The boxes the reader named as cut off: a header key, a line's column for every line, or one line's box ("lines[2].rack").
function cutBoxes(keys: string[]): (key: string, line?: number) => boolean {
  const cut = new Set(keys.map(key => key.trim().replace(/^(?:header|lines)\./, '').replace(/^lines\[\]\./, '')));
  return (key, line) => cut.has(key) || (line !== undefined && cut.has(`lines[${line}].${key}`));
}

const asWritten = (field: Field, isCut: boolean, lineStruck = false): Value => (
  { value: textOf(field) || null, read: null, marks: marksOf(doubt(field, isCut, lineStruck)) });

// ----- numbers --------------------------------------------------------------------------------------------------------------------------
/** A whole number above 0, with or without thousands commas and a unit; null for anything else. */
export function wholeNumber(text: string): number | null {
  const plain = plainDigits(text).trim().replace(/\s*(?:kgs?|bags?|nos|pcs|pkgs?)\.?$/i, '').replace(/[,\s]/g, '').replace(/\.0*$/, '');
  if (!/^\d{1,9}$/.test(plain)) return null;
  return Number(plain) || null;
}
function numberValue(field: Field, isCut: boolean, lineStruck: boolean): Value<number> {
  const text = textOf(field);
  const value = wholeNumber(text);
  const unclear = text !== '' && value === null;
  return { value, read: unclear ? text : null, marks: marksOf(doubt(field, isCut, lineStruck), unclear && 'hardToRead') };
}

// ----- the header -----------------------------------------------------------------------------------------------------------------------
/** The number as it is saved: the printed prefix and the written number, in capitals, without spaces. */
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
  if (from === '' || sameText(from, name)) return person(header.name, cut('name'), customers);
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
type Row = { line: Line; cut: (key: string) => boolean; struck: boolean };

/** The three parts of "Rank/Room No." as rack, floor and chamber, by the one fixed rule; null when they cannot be divided. */
export function splitPlace(...parts: string[]): { rack: string; floor: string; chamber: string } | null {
  const floors: string[] = [], chambers: string[] = [], rest: string[] = [];
  for (const part of parts) {
    const pieces = plainDigits(part).toUpperCase().replace(/[\s/.,]+/g, '|')
      .replace(/BAS[EC]|F\d/g, floor => `|${floor.startsWith('B') ? 'BASE' : floor}|`).split('|').filter(piece => piece !== '');
    for (const piece of pieces) (/^(?:BASE|F\d)$/.test(piece) ? floors : /^C\d+$/.test(piece) ? chambers : rest).push(piece);
  }
  const rack = rest.join('');
  if (floors.length > 1 || chambers.length > 1 || !/^(?:\d+(?:-\d+)?-?[A-D]*-?(?:GAL)?)?$/.test(rack)) return null;
  return { rack, floor: floors.join(''), chamber: chambers.join('') };
}

function placeValues({ line, cut, struck }: Row): Pick<ReadLine, 'rack' | 'floor' | 'chamber'> {
  const doubts = {
    rack: doubt(line.rack, cut('rack'), struck), floor: doubt(line.floor, cut('floor'), struck), chamber: doubt(line.chamber, cut('chamber'), struck),
  };
  const written = [line.rack, line.floor, line.chamber].map(textOf);
  const parts = splitPlace(...written);
  const none = (): Value => ({ value: null, read: null, marks: [] });
  if (!parts) {
    return { rack: { value: null, read: written.filter(text => text !== '').join(' / '), marks: marksOf('rackParts', ...Object.values(doubts)) }, floor: none(), chamber: none() };
  }
  const part = (key: 'rack' | 'floor' | 'chamber'): Value => ({ value: parts[key] || null, read: null, marks: marksOf(doubts[key]) });
  return { rack: part('rack'), floor: part('floor'), chamber: part('chamber') };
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

function itemValue(rows: Row[], name: string, packing: string, find: FindItem): { item: Named; entry: Entry | null } {
  const match = find(name, packing);
  const doubts = rows.flatMap(({ line, cut, struck }) => [doubt(line.particulars, cut('particulars'), struck), doubt(line.packing, cut('packing'), struck)]);
  return { item: namedValue(match, itemText(name, packing), ...doubts), entry: match.entry };
}

// An item written once at the top of the page holds for the lines under it whose own box is blank, up to the next line that names an
// item itself: what a blank box after that one means is not certain, so it stays empty. A line with another packing is another item of
// the list, so it is matched on its own.
function linesAndHeading(all: Row[], items: Entry[]): Pick<Reading, 'lines' | 'headingItem'> {
  const find = itemFinder(items);
  const name = all.length > 0 ? textOf(all[0].line.particulars) : '';
  const next = all.findIndex((row, index) => index > 0 && !isBlank(row.line.particulars));
  const under = name === '' ? 1 : next === -1 ? all.length : next;
  const top = all[0];
  // The item alone in its row: a heading, not a line of its own.
  const alone = under > 1 && PLACE_AND_AMOUNT.every(key => isBlank(top.line[key]));
  const rows = alone ? all.slice(1) : all;
  const reach = alone ? under - 1 : under;
  const packing = firstText(all.slice(0, under).map(row => textOf(row.line.packing)));
  const samePacking = (row: Row) => isBlank(row.line.packing) || sameText(textOf(row.line.packing), packing);
  const covered = under > 1 ? rows.flatMap((row, index) => (index < reach && samePacking(row) ? [index] : [])) : [];
  const heading = covered.length > (alone ? 0 : 1) ? itemValue([...(alone ? [top] : []), ...covered.map(index => rows[index])], name, packing, find) : null;

  const lines = rows.map((row, index): ReadLine => {
    const { line, cut, struck } = row;
    let item = noName(marksOf(doubt(line.particulars, cut('particulars'), struck)));
    let entry: Entry | null = null;
    if (heading && covered.includes(index)) {
      entry = heading.entry;
      item = { ...noName(), value: heading.item.value, name: heading.item.name };
    } else {
      const own = textOf(line.particulars) || (index < reach ? name : '');
      if (own !== '') ({ item, entry } = itemValue([row], own, textOf(line.packing), find));
    }
    let weight = numberValue(line.approx_wt_kg, cut('approx_wt_kg'), struck);
    if (entry?.weighed === false && !isBlank(line.approx_wt_kg)) {
      weight = { value: null, read: textOf(line.approx_wt_kg), marks: marksOf('noWeight', ...weight.marks.map(mark => mark.reason)) };
    }
    return {
      item, quantity: numberValue(line.quantity, cut('quantity'), struck), weight, ...placeValues(row),
      mark: asWritten(line.party_mark, cut('party_mark'), struck),
      marks: marksOf(struck && 'struckOut'),
    };
  });
  return { lines, headingItem: heading && { ...heading.item, lines: covered } };
}

// ----- the whole page -------------------------------------------------------------------------------------------------------------------
export function buildReading(answer: Page, lists: Lists, facts: Facts): Reading {
  const { header, page } = answer;
  const cut = cutBoxes(page.cut_off_fields);
  const number = grnNumber(answer);
  // Struck-out rows and rows with nothing in them are left out. A row's place on the page is kept for the boxes named as cut off.
  const rows: Row[] = answer.lines.map((line, index) => ({ line, cut: (key: string) => cut(key, index), struck: mayBeStruck(line) }))
    .filter(({ line }) => !line.struck_out && FILLING.some(key => !isBlank(line[key]) || line[key].doubt));
  const { lines, headingItem } = linesAndHeading(rows, lists.items);
  const total = wholeNumber(textOf(header.page_total));
  const sender = person(header.through, cut('through'), lists.customers);
  const sum = lines.reduce((all, line) => all + (line.quantity.value ?? 0), 0);
  return {
    grnNumber: facts.numberUsed ? { ...number, marks: [...marksOf('numberUsed'), ...number.marks] } : number,
    date: dateValue(answer, facts.today),
    vehicle: vehicleValue(header.truck_no, cut('truck_no')),
    remarks: asWritten(header.remarks, cut('remarks')),
    customer: customerValue(answer, lists.customers),
    sender,
    supervisor: person(header.supervised_by, cut('supervised_by'), lists.supervisors),
    // Something may stand there that could not be read: then the sender is not taken from the customer either.
    hasThrough: !isBlank(header.through) || sender.marks.length > 0,
    headingItem,
    lines,
    pageTotal: total === null ? null : { total, sum, matches: total === sum },
  };
}
