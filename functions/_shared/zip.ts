// A zip writer for generated files (WH-158, the accountant pack). zipDeflated compresses each file (method 8) while it is being made, one
// after the other, so that no file is ever held whole (WH-746); zipStored keeps small files as they are (method 0). Names are UTF-8 (flag
// bit 11), with a CRC-32 (IEEE) and the same DOS date and time for every file, taken from `made` on India's clock. No data descriptors, no
// ZIP64, no comment, no extra fields: the same files and the same moment always give the same bytes. Runs under Deno and Node alike (only
// Uint8Array, DataView, TextEncoder and CompressionStream).

export interface ZipFile { name: string; bytes: Uint8Array }
/** A file in pieces, in order; `parts` is called once, when the file's turn has come. No piece ends inside a character. */
export interface ZipTextFile { name: string; parts: () => Iterable<string> }
/** The compressed files are larger than the caller allows. */
export class ZipTooLarge extends Error {}

const LOCAL_HEADER = 0x04034b50;
const CENTRAL_HEADER = 0x02014b50;
const END_OF_CENTRAL_DIRECTORY = 0x06054b50;
const VERSION = 20; // 2.0, the version that reads a stored or deflated entry; host 0 (MS-DOS), so no Unix mode bits are claimed
const FLAG_UTF8_NAMES = 0x0800;
const METHOD_STORED = 0;
const METHOD_DEFLATED = 8;
const BLOCK_CHARACTERS = 65536; // a file goes to the compressor in blocks of about this many characters
const MAX_ENTRIES = 0xffff;
const MAX_OFFSET = 0xffffffff;
const INDIA_OFFSET_MS = 330 * 60 * 1000; // UTC+05:30, no daylight saving

let crcTable: Uint32Array | null = null;

function table(): Uint32Array {
  if (crcTable) return crcTable;
  const t = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[n] = c >>> 0;
  }
  crcTable = t;
  return t;
}

const CRC_START = 0xffffffff;
function crcOver(crc: number, bytes: Uint8Array): number {
  const t = table();
  let c = crc;
  for (let i = 0; i < bytes.length; i++) c = t[(c ^ bytes[i]) & 0xff] ^ (c >>> 8);
  return c;
}
const crcEnd = (crc: number): number => (crc ^ 0xffffffff) >>> 0;

/** CRC-32 (IEEE 802.3, the zip checksum) of the bytes. */
export function crc32(bytes: Uint8Array): number {
  return crcEnd(crcOver(CRC_START, bytes));
}

/** The DOS time and date fields of a moment on India's clock (years before 1980 are written as 1980-01-01 00:00:00). */
function dosDateTime(made: Date): { time: number; date: number } {
  const ms = made.getTime();
  if (!Number.isFinite(ms)) throw new Error('zip: the time of the files is not a valid date');
  const india = new Date(ms + INDIA_OFFSET_MS);
  const year = india.getUTCFullYear();
  if (year < 1980) return { time: 0, date: (1 << 5) | 1 };
  if (year > 2107) throw new Error('zip: a zip cannot hold a date after 2107');
  return {
    time: (india.getUTCHours() << 11) | (india.getUTCMinutes() << 5) | (india.getUTCSeconds() >> 1),
    date: ((year - 1980) << 9) | ((india.getUTCMonth() + 1) << 5) | india.getUTCDate(),
  };
}

/** What the zip holds of one file: its content as written (`data`, `stored` bytes) and the size and checksum of the file itself. */
interface Entry { name: Uint8Array; method: number; crc: number; size: number; stored: number; data: Uint8Array[] }

/** The names as bytes, in order. Throws for a name that is not a relative path, is given twice or is too long. */
function entryNames(files: { name: string }[]): Uint8Array[] {
  if (files.length > MAX_ENTRIES) throw new Error('zip: too many files for one zip');
  const encoder = new TextEncoder();
  const seen = new Set<string>();
  return files.map(file => {
    if (typeof file.name !== 'string' || file.name === '' || file.name.startsWith('/') || file.name.includes('\\') ||
      file.name.split('/').includes('..')) throw new Error('zip: a file name must be a relative path');
    if (seen.has(file.name)) throw new Error(`zip: the name ${file.name} is given twice`);
    seen.add(file.name);
    const name = encoder.encode(file.name);
    if (name.length > 0xffff) throw new Error('zip: a file name is too long');
    return name;
  });
}

/** One zip holding the files in the order given, each stored as it is. Throws when the set does not fit a zip without ZIP64. */
export function zipStored(files: ZipFile[], made: Date): Uint8Array {
  const names = entryNames(files);
  return written(files.map((file, i) => ({ name: names[i], method: METHOD_STORED, crc: crc32(file.bytes), size: file.bytes.length,
    stored: file.bytes.length, data: [file.bytes] })), made);
}

/** The text of a file in blocks of bytes. */
function* blocks(parts: Iterable<string>): Generator<Uint8Array<ArrayBuffer>> {
  const encoder = new TextEncoder();
  let text = '';
  for (const part of parts) {
    text += part;
    if (text.length >= BLOCK_CHARACTERS) { yield encoder.encode(text); text = ''; }
  }
  if (text !== '') yield encoder.encode(text);
}

async function deflated(name: Uint8Array, parts: Iterable<string>, maxStored: number): Promise<Entry> {
  const compressor = new CompressionStream('deflate-raw');
  const entry: Entry = { name, method: METHOD_DEFLATED, crc: CRC_START, size: 0, stored: 0, data: [] };
  const write = async () => {
    const writer = compressor.writable.getWriter();
    try {
      for (const block of blocks(parts)) {
        entry.crc = crcOver(entry.crc, block);
        entry.size += block.length;
        await writer.write(block);
      }
      await writer.close();
    } catch (error) {
      await writer.abort(error).catch(() => {});
      throw error;
    }
  };
  const read = async () => {
    const reader = compressor.readable.getReader();
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return;
      entry.data.push(value);
      entry.stored += value.length;
      if (entry.stored > maxStored) {
        const error = new ZipTooLarge('zip: the files are larger than allowed');
        await reader.cancel(error).catch(() => {});
        throw error;
      }
    }
  };
  // The writer's own error (a value a file cannot hold) says more than the reader's, so it goes first.
  const [writing, reading] = await Promise.allSettled([write(), read()]);
  if (reading.status === 'rejected' && reading.reason instanceof ZipTooLarge) throw reading.reason;
  if (writing.status === 'rejected') throw writing.reason;
  if (reading.status === 'rejected') throw reading.reason;
  entry.crc = crcEnd(entry.crc);
  return entry;
}

/** One zip holding the files in the order given, each compressed while it is made, one after the other. Throws ZipTooLarge as soon as the
 * compressed files pass `maxBytes`, and an Error when the set does not fit a zip without ZIP64. */
export async function zipDeflated(files: ZipTextFile[], made: Date, maxBytes: number): Promise<Uint8Array<ArrayBuffer>> {
  const names = entryNames(files);
  const entries: Entry[] = [];
  let stored = 0;
  for (const [i, file] of files.entries()) {
    const entry = await deflated(names[i], file.parts(), maxBytes - stored);
    stored += entry.stored;
    entries.push(entry);
  }
  return written(entries, made);
}

/** The zip of the entries: each with its header, then the central directory. */
function written(entries: Entry[], made: Date): Uint8Array<ArrayBuffer> {
  const { time, date } = dosDateTime(made);
  let localSize = 0;
  for (const e of entries) localSize += 30 + e.name.length + e.stored;
  let centralSize = 0;
  for (const e of entries) centralSize += 46 + e.name.length;
  if (localSize > MAX_OFFSET || centralSize > MAX_OFFSET || localSize + centralSize + 22 > MAX_OFFSET || entries.some(e => e.size > MAX_OFFSET)) {
    throw new Error('zip: the files are too large for a zip without ZIP64');
  }

  const out = new Uint8Array(localSize + centralSize + 22);
  const view = new DataView(out.buffer);
  const offsets: number[] = [];
  let p = 0;
  for (const e of entries) {
    offsets.push(p);
    view.setUint32(p, LOCAL_HEADER, true);
    view.setUint16(p + 4, VERSION, true);
    view.setUint16(p + 6, FLAG_UTF8_NAMES, true);
    view.setUint16(p + 8, e.method, true);
    view.setUint16(p + 10, time, true);
    view.setUint16(p + 12, date, true);
    view.setUint32(p + 14, e.crc, true);
    view.setUint32(p + 18, e.stored, true);
    view.setUint32(p + 22, e.size, true);
    view.setUint16(p + 26, e.name.length, true);
    view.setUint16(p + 28, 0, true);
    out.set(e.name, p + 30);
    p += 30 + e.name.length;
    for (const piece of e.data) { out.set(piece, p); p += piece.length; }
  }
  const centralStart = p;
  entries.forEach((e, i) => {
    view.setUint32(p, CENTRAL_HEADER, true);
    view.setUint16(p + 4, VERSION, true);
    view.setUint16(p + 6, VERSION, true);
    view.setUint16(p + 8, FLAG_UTF8_NAMES, true);
    view.setUint16(p + 10, e.method, true);
    view.setUint16(p + 12, time, true);
    view.setUint16(p + 14, date, true);
    view.setUint32(p + 16, e.crc, true);
    view.setUint32(p + 20, e.stored, true);
    view.setUint32(p + 24, e.size, true);
    view.setUint16(p + 28, e.name.length, true);
    // extra length, comment length, disk number, internal and external attributes: all 0
    view.setUint32(p + 42, offsets[i], true);
    out.set(e.name, p + 46);
    p += 46 + e.name.length;
  });
  view.setUint32(p, END_OF_CENTRAL_DIRECTORY, true);
  view.setUint16(p + 8, entries.length, true);
  view.setUint16(p + 10, entries.length, true);
  view.setUint32(p + 12, p - centralStart, true);
  view.setUint32(p + 16, centralStart, true);
  // disk numbers and comment length: 0
  return out;
}
