// "Rank/Room No." of a line as rack, floor and chamber, by the facility's own two lists (its "Rack buttons"; product spec 3b). A floor or a
// chamber is found by its label in whichever of the three parts it was read, and what is left is the rack: no shape of a rack, a floor or a
// chamber is written here. The lists are read with the caller's own rights and are compared here: they never leave the server.

import { plainDigits } from './names.ts';

/** The labels of the two lists, as the facility spells them. */
export type PlaceLabels = { floor: string[]; chamber: string[] };
/** `unsure`: a person should look. A label was read with one wrong letter, has a number that is not in the lists, is as near to one label as to
 * another, or was cut out of a word; or only a number is left in the floor's or the chamber's own part. */
export type Place = { rack: string; floor: string; chamber: string; unsure: boolean };
/** The three parts as they were read; null when two floors or two chambers stand on the line. */
export type DividePlace = (rack: string, floor: string, chamber: string) => Place | null;

/** A label of so many letters is known anywhere, also with a wrong letter or with letters of the rack right after it. A shorter one is too
 * much like what is written of a rack: a wrong letter counts only where the label fills its own part. */
const LONG_LABEL = 4;

const LETTER = /\p{L}/u, NUMBER = /^\d/;
// Between two characters of a label: whatever spaces and hyphens the page has there.
const GAP = '[ -]*';

// The compared form: capitals, digits 0-9, one kind of hyphen, and one space for whatever parts two pieces.
const plain = (text: string): string => plainDigits(text).toUpperCase().replace(/[\p{Pd}\u2212]/gu, '-').replace(/[\s/.,|]+/g, ' ').trim();

// A label as its numbers and its other characters. A hyphen counts at its ends ("-1" is not "1") and, as a space does, between two numbers.
const unitsOf = (label: string): string[] => plain(label).match(/\d+(?:[ -]+\d+)*|^-+|-+$|[^ \d-]/gu) ?? [];
const exactly = (unit: string): string => unit.replace(/[\\^$*+?()[\]{}]/g, '\\$&').replace(/(?<=\d)[ -]+(?=\d)/g, '[ -]+');
const anyNumber = (unit: string): string => (NUMBER.test(unit) ? exactly(unit).replace(/\d+/g, '(\\d+)') : exactly(unit));

type Kind = 'floor' | 'chamber';
type Rule = { kind: Kind; pattern: RegExp; value: (found: RegExpExecArray) => string; unsure: boolean; rivals: RegExp[] };
type Rules = { exact: Rule; otherNumber: Rule | null; wrongLetter: Rule | null; near: RegExp | null };

// The patterns of one label, for the three parts written as "rack/floor/chamber".
function rulesOf(kind: Kind, label: string): Rules {
  const units = unitsOf(label), first = units[0], last = units[units.length - 1];
  const letters = units.filter(unit => LETTER.test(unit)).length;
  // One character, or digits only: at the end of a longer piece, or alone in the rack's part, that is a rack ("24A", "12").
  const slight = letters === 0 || (plain(label).match(/[\p{L}\d]/gu) ?? []).length < 2;
  const sourceOf = (one: (unit: string, index: number) => string): string => `(?:${units.map(one).join(GAP)})`;

  // Also written together with the rack ("24CF1"), but not a part of a longer number, nor a short one of a longer word: F1 is not in F10, nor
  // UP in UPPER.
  const before = NUMBER.test(first) ? '(?<!\\d)' : '';
  const after = NUMBER.test(last) ? '(?!\\d)' : letters < LONG_LABEL ? '(?![\\p{L}\\p{M}])' : '(?!\\p{M})';
  const anywhere = (source: string): RegExp => new RegExp(`${before}${source}${after}`, 'u');
  const pieceOfItsOwn = (source: string): RegExp => new RegExp(`(?<=[ /])${source}(?![^ /])`, 'u');
  const wholeOwnPart = (source: string): RegExp => new RegExp(kind === 'floor' ? `(?<=^[^/]*/)${source}(?=/)` : `(?<=/[^/]*/)${source}$`, 'u');

  const rule = (pattern: RegExp, unsure: boolean, value: Rule['value'] = () => label): Rule => ({ kind, pattern, value, unsure, rivals: [] });
  const exact = sourceOf(exactly);
  // A label that begins with its number is written like any rack ("3F" and "24F"): with another number it counts only in its own part.
  const numbered = sourceOf(anyNumber);
  const withNumber = (found: RegExpExecArray): string => {
    let index = 1;
    return plainDigits(label).replace(/\d+/g, () => found[index++]);
  };
  const near = slight ? null : `(?:${units.flatMap((unit, at) => (
    LETTER.test(unit) ? [sourceOf((other, index) => (index === at ? '\\p{L}' : exactly(other)))] : [])).join('|')})`;
  return {
    exact: rule(slight ? pieceOfItsOwn(exact) : anywhere(exact), false),
    otherNumber: units.some(unit => NUMBER.test(unit))
      ? rule(slight || NUMBER.test(first) ? wholeOwnPart(numbered) : anywhere(numbered), true, withNumber) : null,
    wrongLetter: near === null ? null : rule(letters < LONG_LABEL ? wholeOwnPart(near) : anywhere(near), true),
    near: near === null ? null : new RegExp(`^${near}$`, 'u'),
  };
}

// Whether a label found at `at` is torn out of a word: two or more letters touch its own ("SHELF 3", "BASEMENT") and no number stands before
// it in the same piece. With a number there, or with one letter, it was written together with the rack ("24CF1", "BASEC").
const NOT_IN_WORD = /[^\p{L}\p{M}]/u;
function isOutOfWord(line: string, label: string, at: number): boolean {
  const before = line.slice(0, at).split(/[ /]/).pop() ?? '';
  if (/\d/.test(before)) return false;
  const start = /^\p{L}/u.test(label) ? before.split(NOT_IN_WORD).pop() ?? '' : '';
  const end = /[\p{L}\p{M}]$/u.test(label) ? line.slice(at + label.length).split(NOT_IN_WORD)[0] : '';
  return (`${start}${end}`.match(/\p{L}/gu) ?? []).length > 1;
}

// Whether only a number is left in the floor's or the chamber's own part ("31C/|/4"): more likely a floor or a chamber without its letter than
// a piece of the rack. A number that stood there with a label is the rack when nothing else is left on the line ("/24|/|").
function hasLoneNumber(line: string): boolean {
  const parts = line.split('/'), left = parts.map(part => part.replace(/[- |]/g, ''));
  return left.some((text, index) => index > 0 && /^\d+$/.test(text) && !(parts[index].includes('|') && left.join('') === text));
}

/** How the lines of a page are divided at a facility with these lists. */
export function placeDivider(labels: PlaceLabels): DividePlace {
  // The longest label first: "ROOM 2" is not the floor "ROOM" and a 2.
  const all = (['floor', 'chamber'] as const).flatMap(kind => labels[kind].map(label => ({ kind, label })))
    .filter(({ label }) => unitsOf(label).length > 0).sort((a, b) => plain(b.label).length - plain(a.label).length)
    .map(({ kind, label }) => rulesOf(kind, label));
  // What is as near to another label is neither of them: it stays where it is.
  for (const { wrongLetter, near } of all) {
    if (wrongLetter) wrongLetter.rivals = all.flatMap(other => (other.near && other.near !== near ? [other.near] : []));
  }
  // As the lists have it, then with another number, then with one wrong letter.
  const rules = [...all.map(label => label.exact), ...all.map(label => label.otherNumber), ...all.map(label => label.wrongLetter)]
    .filter(rule => rule !== null);

  return (...parts) => {
    let line = parts.map(plain).join('/');
    const place: Place = { rack: '', floor: '', chamber: '', unsure: false };
    const next = (): { rule: Rule; found: RegExpExecArray } | null => {
      for (const rule of rules) {
        const found = rule.pattern.exec(line);
        if (found && !rule.rivals.some(rival => rival.test(found[0]))) return { rule, found };
      }
      return null;
    };
    // Each label found is cut out, with a "|" in its place; after it the rules start again, as what stood before it may end there now.
    for (let step = next(); step; step = next()) {
      const { rule, found } = step;
      if (place[rule.kind] !== '') return null;
      place[rule.kind] = rule.value(found);
      place.unsure ||= rule.unsure || isOutOfWord(line, found[0], found.index);
      line = `${line.slice(0, found.index)}|${line.slice(found.index + found[0].length)}`;
    }
    // A pattern that still fits is that of a wrong letter, as near to one label as to another. A facility without labels has no marks.
    place.unsure ||= rules.some(rule => rule.pattern.test(line)) || (rules.length > 0 && hasLoneNumber(line));
    // A hyphen that joins the rack to a label, or to nothing, goes: it stays only where more of the rack follows.
    place.rack = line.replace(/[- |]*\|[- |]*/g, joint => (joint.includes('-') ? '|' : '')).replace(/[ /]/g, '')
      .replace(/^\|+|[-|]+$/g, '').replace(/\|+/g, '-');
    return place;
  };
}
