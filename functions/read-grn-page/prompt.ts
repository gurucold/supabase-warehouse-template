// What the reader is asked, and the shape of its answer.
//
// The text and the answer's shape are the ones measured on the owner's pages (WH-706). Two things were added after that measurement and
// have not been measured: the page's handwritten total (header.page_total, and its rule), and values that stand only in the remarks
// (their rule, and the reason "from notes"). Change nothing here without measuring again.

export const MODEL = 'claude-haiku-5-5';
export const EFFORT = 'high';
export const MAX_TOKENS = 32000;

/** The reason the reader is told to give for a value that stands only in the remarks. */
export const FROM_NOTES = 'from notes';

export const PROMPT = `You are reading one photographed page of a cold-storage goods received register (G.R.N.).
The page is a printed form filled in by hand, in English, Gujarati or both. Handwriting may be poor.

Read every handwritten value exactly as written. Rules:
- One GRN per page. Header: From, Name, Through, G.R.N. No. (printed prefix in grn_prefix, number in grn_number), Date as day / month / year (year as written, "20" is printed before it: give the full year, e.g. 2026).
- Lines, one per written row, in order: Item No., Particulars, Nature of Packing, No. of Quantity, Approx Wt. Kg. (number only, drop "kg"), Rank/Room No. written as three parts one under the other: top = rack, middle = floor, bottom = chamber; Party Mark; Our Mark.
- Bottom: Remarks, Truck No., the other "...by" line (value in by_line, its printed label in page.by_line_label), Supervised by, PAN No.
- Gujarati digits become 0-9 digits. Keep names in the script they are written in.
- A field with nothing written is null. Never guess or invent a value for an empty field. Do not copy a value from one line to another unless the paper uses ditto marks (then give the repeated value and set doubt true with reason "ditto").
- Set doubt true whenever you are not sure of a value, with a short reason. Prefer doubt over a confident wrong value.
- A struck-out line: struck_out true.
- If part of the form runs off the photo edge, set cut_off and list the field keys.
- List the printed labels you see in page.printed_labels.
- If a total number of packages for the whole page is written by hand, give it in header.page_total. Never add one up yourself.
- If a value for a header field or for the lines stands only in the remarks and its own box is empty, give it in its own field too, with doubt true and reason "${FROM_NOTES}".
Return only the JSON. In this answer format, give an empty string "" for "value" or "reason" wherever these instructions say null.`;

export const HEADER_FIELDS = ['from', 'name', 'through', 'grn_prefix', 'grn_number', 'date_day', 'date_month', 'date_year', 'remarks',
  'truck_no', 'by_line', 'supervised_by', 'pan_no', 'page_total'] as const;
export const LINE_FIELDS = ['item_no', 'particulars', 'packing', 'quantity', 'approx_wt_kg', 'rack', 'floor', 'chamber', 'party_mark',
  'our_mark'] as const;

type Schema = Record<string, unknown>;
const object = (properties: Schema): Schema => ({ type: 'object', properties, required: Object.keys(properties), additionalProperties: false });
const fields = (names: readonly string[]): Schema => Object.fromEntries(names.map(name => [name, { $ref: '#/$defs/f' }]));
const list = (description: string): Schema => ({ type: 'array', items: { type: 'string' }, description });

// Every value has one shape, defined once: this model refuses the schema when it is written out for each field.
export const ANSWER_SCHEMA: Schema = {
  ...object({
    page: object({
      is_register_page: { type: 'boolean' },
      grn_count_on_page: { type: 'integer' },
      cut_off: { type: 'boolean', description: 'true if part of the form runs off the photo edge.' },
      cut_off_fields: list('Field keys (from this schema) that are cut off.'),
      unreadable: { type: 'boolean', description: 'true if the page as a whole cannot be read.' },
      printed_labels: list('Every printed (not handwritten) field and column label on the form, in order.'),
      by_line_label: { type: ['string', 'null'], description: "The printed label of the '...by' line at the bottom other than 'Supervised by'." },
      weight_is_per_package: { type: ['boolean', 'null'], description: 'true if Approx Wt. looks like the weight of one package, false if it looks like the line total, null if unclear.' },
      language: { type: 'string', enum: ['english', 'gujarati', 'mixed'] },
    }),
    header: object(fields(HEADER_FIELDS)),
    lines: { type: 'array', items: object({ ...fields(LINE_FIELDS), struck_out: { type: 'boolean' } }) },
  }),
  $defs: {
    f: object({
      value: { type: 'string', description: 'Value as written on paper; an empty string if the field is empty or not on the page.' },
      doubt: { type: 'boolean', description: 'true if you are not sure of this value (hard to read, ambiguous, cut off, overwritten).' },
      reason: { type: 'string', description: 'Short reason for doubt; an empty string if no doubt.' },
    }),
  },
};

export type Field = { value: string; doubt: boolean; reason: string };
export type Header = Record<typeof HEADER_FIELDS[number], Field>;
export type Line = Record<typeof LINE_FIELDS[number], Field> & { struck_out: boolean };
export type Page = {
  page: { is_register_page: boolean; grn_count_on_page: number; cut_off: boolean; cut_off_fields: string[]; unreadable: boolean };
  header: Header;
  lines: Line[];
};

const isObject = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null && !Array.isArray(value);
const isField = (value: unknown): value is Field =>
  isObject(value) && typeof value.value === 'string' && typeof value.doubt === 'boolean' && typeof value.reason === 'string';
const hasFields = (value: Record<string, unknown>, names: readonly string[]) => names.every(name => isField(value[name]));

/** The reader's answer, checked again here: null when it is not JSON or not in the asked shape. */
export function parseAnswer(text: string): Page | null {
  let answer: unknown;
  try { answer = JSON.parse(text); } catch { return null; }
  if (!isObject(answer) || !isObject(answer.page) || !isObject(answer.header) || !Array.isArray(answer.lines)) return null;
  const { page, header, lines } = answer;
  const good = typeof page.is_register_page === 'boolean' && Number.isSafeInteger(page.grn_count_on_page)
    && typeof page.cut_off === 'boolean' && typeof page.unreadable === 'boolean'
    && Array.isArray(page.cut_off_fields) && page.cut_off_fields.every(key => typeof key === 'string')
    && hasFields(header, HEADER_FIELDS)
    && lines.every(line => isObject(line) && typeof line.struck_out === 'boolean' && hasFields(line, LINE_FIELDS));
  return good ? answer as Page : null;
}
