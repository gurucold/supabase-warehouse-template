// WH-520: tests/held_photos_after_decision.sql runs a COPY of the backfill of migration "held photos after decision" (an anonymous DO block
// cannot be called from a suite). This keeps the copy identical to the migration, so a change to the backfill is run by the suite.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const root = new URL('../', import.meta.url);
const file = readdirSync(fileURLToPath(new URL('migrations/', root))).filter((f) => /^\d+_held_photos_after_decision\.sql$/.test(f));
const migration = readFileSync(new URL(`migrations/${file[0]}`, root), 'utf8');
const suite = readFileSync(new URL('tests/held_photos_after_decision.sql', root), 'utf8');
const block = (text) => text.match(/^DO \$backfill\$\n[\s\S]*?^END \$backfill\$;$/gm) ?? [];

test('the migration has exactly one backfill block', () => {
  assert.equal(file.length, 1);
  assert.equal(block(migration).length, 1);
});

test('the suite runs the migration backfill twice, word for word', () => {
  const [original] = block(migration);
  assert.match(original, /UPDATE public\.held_items c/);
  assert.deepEqual(block(suite), [original, original]);
});
