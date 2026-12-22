// The photo as it goes to the Claude API: the same picture without its metadata.
//
// A phone writes the place, the time and the phone's name into a photo (EXIF, XMP, maker notes), and may put a second picture with its
// own metadata after the first. Only what is needed to show the first picture is copied: no APPn segment, no comment, nothing after its
// end. Two exceptions, neither about a person or a place: the 12 bytes of the Adobe segment, which say how the colours are stored,
// and the orientation, written back alone when it is not the normal one.
//
// Throws BadPhoto for anything that is not one whole JPEG of at most MAX_SIDE a side.

export const MAX_SIDE = 8000;
/**
 * Segments before the end of the picture, kept or not. A phone writes some tens, and a progressive photo two or three for each of its
 * scans, of which it has about ten; a made-up file could hold millions, each of them work and memory here.
 */
export const MAX_SEGMENTS = 1000;

export class BadPhoto extends Error {}

const SOI = 0xd8, EOI = 0xd9, SOS = 0xda, COM = 0xfe, APP0 = 0xe0, APP1 = 0xe1, APP14 = 0xee, APP15 = 0xef;
const isFrame = (marker: number) => marker >= 0xc0 && marker <= 0xcf && marker !== 0xc4 && marker !== 0xc8 && marker !== 0xcc;
const isRestart = (marker: number) => marker >= 0xd0 && marker <= 0xd7;

const startsWith = (bytes: Uint8Array, text: string) => [...text].every((letter, index) => bytes[index] === letter.charCodeAt(0));

// The orientation (2 to 8) of an EXIF segment's content; 1, the normal one, when it says nothing usable.
function orientation(exif: Uint8Array): number {
  const tiff = exif.subarray(6);
  if (tiff.length < 14) return 1;
  const view = new DataView(tiff.buffer, tiff.byteOffset, tiff.byteLength);
  const little = startsWith(tiff, 'II');
  if (!little && !startsWith(tiff, 'MM')) return 1;
  const directory = view.getUint32(4, little);
  if (directory + 2 > tiff.length) return 1;
  const entries = view.getUint16(directory, little);
  for (let at = directory + 2, left = entries; left > 0 && at + 12 <= tiff.length; at += 12, left--) {
    if (view.getUint16(at, little) !== 0x0112) continue;
    const value = view.getUint16(at + 8, little);
    return value >= 1 && value <= 8 ? value : 1;
  }
  return 1;
}

// An EXIF segment that holds the orientation and nothing else.
const orientationSegment = (value: number) => new Uint8Array([
  0xff, APP1, 0x00, 0x22, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00, // length 34, "Exif\0\0"
  0x4d, 0x4d, 0x00, 0x2a, 0x00, 0x00, 0x00, 0x08, 0x00, 0x01, // big endian, one entry
  0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, value, 0x00, 0x00, // orientation, one short
  0x00, 0x00, 0x00, 0x00, // no further directory
]);

export function cleanJpeg(photo: Uint8Array): Uint8Array {
  if (photo[0] !== 0xff || photo[1] !== SOI) throw new BadPhoto('not a JPEG');
  const kept: Uint8Array[] = [];
  let turned = 1;
  let exifSeen = false, frameSeen = false, scanSeen = false;
  let at = 2;
  for (let segments = 1; ; segments++) {
    if (photo[at] !== 0xff) throw new BadPhoto('damaged');
    while (photo[at + 1] === 0xff) at++; // fill bytes
    const marker = photo[at + 1];
    if (marker === EOI) break;
    // Restart markers belong to the picture data (below); no camera writes one, or any other marker without a length, between segments.
    if (marker === undefined || marker < 0xc0 || marker === SOI || isRestart(marker)) throw new BadPhoto('damaged');
    if (segments > MAX_SEGMENTS) throw new BadPhoto('too many segments');
    const length = photo[at + 2] * 256 + photo[at + 3]; // NaN past the end
    const end = at + 2 + length;
    if (!(length >= 2) || end > photo.length) throw new BadPhoto('damaged');
    const content = photo.subarray(at + 4, end);
    if (isFrame(marker)) {
      const height = content[1] * 256 + content[2], width = content[3] * 256 + content[4];
      if (!(height > 0 && width > 0)) throw new BadPhoto('damaged');
      if (height > MAX_SIDE || width > MAX_SIDE) throw new BadPhoto('too large');
      frameSeen = true;
    }
    if (marker === APP1 && !exifSeen && startsWith(content, 'Exif\0\0')) { exifSeen = true; turned = orientation(content); }
    const adobe = marker === APP14 && content.length === 12 && startsWith(content, 'Adobe');
    if (adobe || !(marker === COM || (marker >= APP0 && marker <= APP15))) kept.push(photo.subarray(at, end));
    at = end;
    if (marker === SOS) {
      if (!frameSeen) throw new BadPhoto('damaged');
      scanSeen = true;
      // The picture data runs to the next marker; FF 00 is a data byte and the restart markers belong to it.
      let stop = at;
      while (stop < photo.length && !(photo[stop] === 0xff && photo[stop + 1] !== 0x00 && !isRestart(photo[stop + 1]))) stop++;
      kept.push(photo.subarray(at, stop));
      at = stop;
    }
  }
  if (!scanSeen) throw new BadPhoto('damaged');
  const parts = [new Uint8Array([0xff, SOI]), ...(turned === 1 ? [] : [orientationSegment(turned)]), ...kept, new Uint8Array([0xff, EOI])];
  const clean = new Uint8Array(parts.reduce((sum, part) => sum + part.length, 0));
  let offset = 0;
  for (const part of parts) { clean.set(part, offset); offset += part.length; }
  return clean;
}
