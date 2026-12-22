// Names read from the page against the facility's own lists: customers, items with their packing, and supervisors. A name is filled only
// when one entry clearly leads (NAME_MATCH_MIN and NAME_MATCH_LEAD); otherwise up to MAX_CHOICES entries are offered. The lists are read
// with the caller's own rights and are compared here: they never leave the server.

/** The best entry must be at least this like what was read (1 = the same). */
export const NAME_MATCH_MIN = 0.80;
/** ... and at least this much more like it than the next entry. */
export const NAME_MATCH_LEAD = 0.10;
/** An entry less like it than this is not offered as a choice. */
const NAME_CHOICE_MIN = 0.40;
/** Two words less alike than this are different words: "Mahesh" is not "Ramesh" (0.67), "Patil" may be "Patel" (0.80). */
const WORD_MIN = 0.70;
/** Two names with another number of words are compared as one text when they are at least this alike. */
const TOGETHER_MIN = 0.90;
export const MAX_CHOICES = 3;
// How much of an item's likeness its name and its packing carry, and the packing's part when the list has none for the item.
const ITEM_NAME_PART = 0.7;
const PACKING_UNKNOWN = 0.5;

export type Entry = { id: string; name: string; also?: string | null; packing?: string | null; weighed?: boolean };
export type Choice = { id: string; name: string; packing?: string | null };
export type Match = { entry: Entry | null; exact: boolean; several: boolean; choices: Choice[] };

/** Gujarati and Devanagari digits as 0-9; full-width and similar characters as their plain ones. */
export const plainDigits = (text: string): string => text.normalize('NFKC')
  .replace(/[\u0ae6-\u0aef]/g, digit => String(digit.charCodeAt(0) - 0x0ae6))
  .replace(/[\u0966-\u096f]/g, digit => String(digit.charCodeAt(0) - 0x0966));

// The compared form: small letters, digits and vowel signs, one space between words, without a leading "M/s".
const words = (text: string): string[] => plainDigits(text).toLowerCase().replace(/^\s*m\s*\/\s*s\b\.?/, ' ')
  .split(/[^\p{L}\p{M}\p{N}]+/u).filter(word => word !== '');
const joined = (text: string): string => words(text).join('');

/** The same letters and digits: only case, spaces and punctuation differ. */
export const sameText = (a: string, b: string): boolean => joined(a) === joined(b);

// The number of letters to change, add, drop or swap with their neighbour to get from one text to the other.
function edits(first: string, second: string): number {
  const a = [...first], b = [...second];
  let before: number[] = [], last = b.map((_, j) => j).concat(b.length);
  for (let i = 1; i <= a.length; i++) {
    const row = [i];
    for (let j = 1; j <= b.length; j++) {
      let cost = Math.min(last[j] + 1, row[j - 1] + 1, last[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
      if (i > 1 && j > 1 && a[i - 1] === b[j - 2] && a[i - 2] === b[j - 1]) cost = Math.min(cost, before[j - 2] + 1);
      row.push(cost);
    }
    before = last;
    last = row;
  }
  return last[b.length];
}
const alike = (a: string, b: string): number => (a === b ? 1 : 1 - edits(a, b) / Math.max([...a].length, [...b].length));

function wordAlike(a: string, b: string): number {
  if (a === b) return 1;
  if (Math.min(a.length, b.length) < WORD_MIN * Math.max(a.length, b.length)) return 0; // the length alone says so
  if (/\p{N}/u.test(a + b)) return 0; // "Unit 12" is not "Unit 13"
  const value = alike(a, b);
  return value >= WORD_MIN ? value : 0;
}

// The words of one name of the page, each with the words of the list it was already compared with: a list holds the same words many
// times over, and the server gives a worker little computing time.
type PageWord = { text: string; known: Map<string, number> };
const pageWords = (text: string): PageWord[] => words(text).map(word => ({ text: word, known: new Map() }));
function compare(word: PageWord, other: string): number {
  let value = word.known.get(other);
  if (value === undefined) word.known.set(other, value = wordAlike(word.text, other));
  return value;
}

// 0 (nothing alike) to 1 (the same): how much of the words of each name is found in the other, the mean of the two. A long word weighs
// more, an initial not less than three letters.
const weightOf = (word: string): number => Math.max([...word].length, 3);
function likeness(a: PageWord[], b: string[]): number {
  if (a.length === 0 || b.length === 0) return 0;
  const bestOfB = b.map(() => 0);
  let sumA = 0, weightA = 0, sumB = 0, weightB = 0;
  for (const word of a) {
    let best = 0;
    b.forEach((other, i) => {
      const value = compare(word, other);
      best = Math.max(best, value);
      bestOfB[i] = Math.max(bestOfB[i], value);
    });
    sumA += weightOf(word.text) * best;
    weightA += weightOf(word.text);
  }
  b.forEach((other, i) => { sumB += weightOf(other) * bestOfB[i]; weightB += weightOf(other); });
  const byWord = (sumA / weightA + sumB / weightB) / 2;
  if (a.length === b.length) return byWord;
  // "Ramesh bhai" for "Rameshbhay": words written together or apart.
  const one = a.map(word => word.text).join(''), two = b.join('');
  if (Math.min(one.length, two.length) < TOGETHER_MIN * Math.max(one.length, two.length)) return byWord;
  const whole = alike(one, two);
  return whole >= TOGETHER_MIN ? Math.max(byWord, whole) : byWord;
}

const inOrder = (a: string, b: string): number => (a < b ? -1 : a > b ? 1 : 0);
const rounded = (value: number): number => Math.round(value * 1000) / 1000;

// The words of an entry, worked out once however many names of the page it is compared with.
type EntryWords = { name: string[]; also: string[]; packing: string[] };
const entryWords = new WeakMap<Entry, EntryWords>();
function wordsOf(entry: Entry): EntryWords {
  let found = entryWords.get(entry);
  if (!found) entryWords.set(entry, found = { name: words(entry.name), also: words(entry.also ?? ''), packing: words(entry.packing ?? '') });
  return found;
}

function score(name: PageWord[], packing: PageWord[], entry: Entry): number {
  const own = wordsOf(entry);
  const byName = Math.max(likeness(name, own.name), likeness(name, own.also));
  if (packing.length === 0 || rounded(byName) < NAME_CHOICE_MIN) return rounded(byName); // the packing can only lower it
  const byPacking = own.packing.length > 0 ? likeness(packing, own.packing) : PACKING_UNKNOWN;
  // The right packing never makes up for another name.
  return rounded(Math.min(byName, ITEM_NAME_PART * byName + (1 - ITEM_NAME_PART) * byPacking));
}

const asChoice = (entry: Entry): Choice => (
  { id: entry.id, name: entry.name, ...(entry.packing === undefined ? {} : { packing: entry.packing }) });

/** What was read (an item: with its packing, '' when none is written) against a list. */
export function matchName(name: string, list: readonly Entry[], packing = ''): Match {
  const nameWords = pageWords(name), packingWords = pageWords(packing);
  const ranked = list.map(entry => ({ entry, score: score(nameWords, packingWords, entry) })).filter(row => row.score >= NAME_CHOICE_MIN)
    .sort((a, b) => b.score - a.score || inOrder(a.entry.name, b.entry.name) || inOrder(a.entry.packing ?? '', b.entry.packing ?? '')
      || inOrder(a.entry.id, b.entry.id));
  const [best, next] = ranked;
  if (best && best.score >= NAME_MATCH_MIN && rounded(best.score - (next?.score ?? 0)) >= NAME_MATCH_LEAD) {
    const { entry } = best;
    const exact = (sameText(name, entry.name) || (!!entry.also && sameText(name, entry.also)))
      && (packing === '' || (!!entry.packing && sameText(packing, entry.packing)));
    return { entry, exact, several: false, choices: [] };
  }
  return { entry: null, exact: false, several: !!best && best.score >= NAME_MATCH_MIN, choices: ranked.slice(0, MAX_CHOICES).map(row => asChoice(row.entry)) };
}
