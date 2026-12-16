// WH-605: Per-unit / non-weight items static contract tests (product/tech/per-unit-items-no-weight.md §1).
// Tests-first: migration assertions fail cleanly until migrations/*_item_track_weight.sql lands.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const root = new URL('..', import.meta.url).pathname;
const migrationsDir = join(root, 'migrations');
const stripComments = sql => sql.replace(/\/\*[\s\S]*?\*\//g, '').replace(/--[^\n]*/g, '');

function findItemTrackWeightMigration() {
  const matches = readdirSync(migrationsDir)
    .filter(name => /^\d+_item_track_weight\.sql$/.test(name))
    .sort();
  assert.equal(
    matches.length,
    1,
    `Expected exactly 1 migration matching *_item_track_weight.sql in migrations/, found ${matches.length}: ${matches.join(', ') || '(none)'}`
  );
  const path = join(migrationsDir, matches[0]);
  return { name: matches[0], raw: readFileSync(path, 'utf8'), sql: stripComments(readFileSync(path, 'utf8')) };
}

function escapeRegExp(str) {
  return str.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
}

function sliceBetween(text, startPattern, endPattern, label) {
  const startMatch = text.match(startPattern);
  assert.ok(startMatch, `Missing start marker for ${label}`);
  const afterStart = text.slice(startMatch.index);
  if (!endPattern) return afterStart;
  const endMatch = afterStart.slice(startMatch[0].length).match(endPattern);
  return endMatch ? afterStart.slice(0, startMatch[0].length + endMatch.index) : afterStart;
}

test('migration: exactly one *_item_track_weight.sql migration exists', () => {
  const { name } = findItemTrackWeightMigration();
  assert.match(name, /^\d{14}_item_track_weight\.sql$/);
});

test('schema: ALTER TABLE public.items adds track_weight boolean NOT NULL DEFAULT true', () => {
  const { sql } = findItemTrackWeightMigration();
  assert.match(
    sql,
    /ALTER\s+TABLE\s+(?:ONLY\s+)?public\.items\s+ADD\s+COLUMN\s+(?:IF\s+NOT\s+EXISTS\s+)?track_weight\s+boolean\s+NOT\s+NULL\s+DEFAULT\s+true\b/i,
    'ALTER TABLE public.items must add track_weight boolean NOT NULL DEFAULT true'
  );
});

test('create_item: drops 5-arg overload before creating 6-arg SECURITY DEFINER function with defaulted p_track_weight and proper grants', () => {
  const { sql } = findItemTrackWeightMigration();
  const dropPattern = /DROP\s+FUNCTION\s+(?:IF\s+EXISTS\s+)?public\.create_item\s*\(\s*character\s+varying\s*,\s*character\s+varying\s*,\s*character\s+varying\s*,\s*boolean\s*,\s*uuid\s*\)\s*;/i;
  const createPattern = /CREATE\s+FUNCTION\s+public\.create_item\s*\(([\s\S]*?)\)\s*RETURNS\s+jsonb\b/i;

  const dropMatch = sql.match(dropPattern);
  const createMatch = sql.match(createPattern);
  assert.ok(dropMatch, 'Must DROP old 5-arg public.create_item(character varying, character varying, character varying, boolean, uuid)');
  assert.ok(createMatch, 'Must CREATE 6-arg public.create_item(...) RETURNS jsonb');
  assert.ok(dropMatch.index < createMatch.index, 'Old 5-arg public.create_item must be dropped before creating 6-arg version');

  const params = createMatch[1];
  assert.match(
    params,
    /p_track_weight\s+boolean\s+DEFAULT\s+true\b/i,
    'create_item must accept p_track_weight boolean DEFAULT true'
  );

  const fnBlock = sliceBetween(sql, createPattern, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+/i, 'public.create_item');
  assert.match(fnBlock, /\bSECURITY\s+DEFINER\b/i, 'create_item must be SECURITY DEFINER');
  assert.match(fnBlock, /\bSET\s+search_path\b/i, 'create_item must set search_path');
  assert.match(fnBlock, /warehouse_security\.authorize_rpc\s*\(\s*'create_item'/i, 'create_item must call authorize_rpc');
  assert.match(fnBlock, /INVALID_INPUT/i, 'create_item must refuse mismatched p_rate_from_item with INVALID_INPUT');

  const invalidIdx = fnBlock.search(/INVALID_INPUT/i);
  const insertIdx = fnBlock.search(/INSERT\s+INTO\s+(?:public\.)?items\b/i);
  assert.ok(insertIdx > 0, 'create_item must insert into items');
  assert.ok(invalidIdx > 0 && invalidIdx < insertIdx, 'mismatched p_rate_from_item refusal must happen before INSERT INTO items');

  assert.match(fnBlock, /give_standard_rate\b/i, 'create_item must still guard standard rate assignment with track_weight');
  assert.match(fnBlock, /'track_weight'\s*,\s*(?:\w+\.)?track_weight\b/i, 'create_item return object must include track_weight');

  assert.match(sql, /ALTER\s+FUNCTION\s+public\.create_item\b[^;]*?\bOWNER\s+TO\s+supabase_admin\s*;/i, 'create_item must be owned by supabase_admin');
  assert.match(sql, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.create_item\b[^;]*?\bFROM\s+PUBLIC\b/i, 'create_item must revoke from PUBLIC');
  assert.match(sql, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.create_item\b[^;]*?\banon\b/i, 'create_item must revoke from anon');
  assert.match(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.create_item\b[^;]*?\bTO\s+service_role\s*;/i, 'create_item must grant to service_role');
  assert.match(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.create_item\b[^;]*?\bTO\s+authenticated\s*;/i, 'create_item must grant to authenticated');
});

test('update_item: drops 5-arg overload before creating 6-arg SECURITY DEFINER function with defaulted NULL p_track_weight and proper grants', () => {
  const { sql } = findItemTrackWeightMigration();
  const dropPattern = /DROP\s+FUNCTION\s+(?:IF\s+EXISTS\s+)?public\.update_item\s*\(\s*uuid\s*,\s*character\s+varying\s*,\s*character\s+varying\s*,\s*character\s+varying\s*,\s*boolean\s*\)\s*;/i;
  const createPattern = /CREATE\s+FUNCTION\s+public\.update_item\s*\(([\s\S]*?)\)\s*RETURNS\s+jsonb\b/i;

  const dropMatch = sql.match(dropPattern);
  const createMatch = sql.match(createPattern);
  assert.ok(dropMatch, 'Must DROP old 5-arg public.update_item(uuid, character varying, character varying, character varying, boolean)');
  assert.ok(createMatch, 'Must CREATE 6-arg public.update_item(...) RETURNS jsonb');
  assert.ok(dropMatch.index < createMatch.index, 'Old 5-arg public.update_item must be dropped before creating 6-arg version');

  const params = createMatch[1];
  assert.match(
    params,
    /p_track_weight\s+boolean\s+DEFAULT\s+NULL(?:::boolean)?\b/i,
    'update_item must accept p_track_weight boolean DEFAULT NULL::boolean'
  );

  const fnBlock = sliceBetween(sql, createPattern, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+/i, 'public.update_item');
  assert.match(fnBlock, /\bSECURITY\s+DEFINER\b/i, 'update_item must be SECURITY DEFINER');
  assert.match(fnBlock, /\bSET\s+search_path\b/i, 'update_item must set search_path');
  assert.match(fnBlock, /warehouse_security\.authorize_rpc\s*\(\s*'update_item'/i, 'update_item must call authorize_rpc');
  assert.match(fnBlock, /COALESCE\s*\(\s*p_track_weight\s*,/i, 'update_item must preserve existing track_weight when p_track_weight is NULL');
  assert.match(fnBlock, /'track_weight'\s*,\s*(?:\w+\.)?track_weight\b/i, 'update_item return object must include track_weight');

  assert.match(sql, /ALTER\s+FUNCTION\s+public\.update_item\b[^;]*?\bOWNER\s+TO\s+supabase_admin\s*;/i, 'update_item must be owned by supabase_admin');
  assert.match(sql, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.update_item\b[^;]*?\bFROM\s+PUBLIC\b/i, 'update_item must revoke from PUBLIC');
  assert.match(sql, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+public\.update_item\b[^;]*?\banon\b/i, 'update_item must revoke from anon');
  assert.match(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.update_item\b[^;]*?\bTO\s+service_role\s*;/i, 'update_item must grant to service_role');
  assert.match(sql, /GRANT\s+(?:ALL|EXECUTE)\s+ON\s+FUNCTION\s+public\.update_item\b[^;]*?\bTO\s+authenticated\s*;/i, 'update_item must grant to authenticated');
});

test('standard rate: give_standard_rate checks track_weight = true and set_standard_rate patches 4-arg signature with track_weight in dry-run and loop', () => {
  const { sql } = findItemTrackWeightMigration();

  const givePattern = /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+warehouse_security\.give_standard_rate\s*\(\s*p_item_id\s+uuid\s*,\s*p_from\s+date\s*\)\s*RETURNS\s+integer\b/i;
  const giveBlock = sliceBetween(sql, givePattern, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+|SELECT\s+pg_temp\.patch_function/i, 'warehouse_security.give_standard_rate');
  assert.match(giveBlock, /\bSET\s+search_path\b/i, 'give_standard_rate must preserve SET search_path');
  assert.match(giveBlock, /track_weight\s*=\s*true\b/i, 'give_standard_rate must check track_weight = true');
  assert.match(giveBlock, /RETURN\s+0\s*;/i, 'give_standard_rate must RETURN 0 for non-weight items');
  assert.match(sql, /ALTER\s+FUNCTION\s+warehouse_security\.give_standard_rate\s*\(\s*p_item_id\s+uuid\s*,\s*p_from\s+date\s*\)\s+OWNER\s+TO\s+supabase_admin\s*;/i);
  assert.match(sql, /REVOKE\s+ALL\s+ON\s+FUNCTION\s+warehouse_security\.give_standard_rate\s*\(\s*p_item_id\s+uuid\s*,\s*p_from\s+date\s*\)\s+FROM\s+PUBLIC\b/i);

  const setPatches = [
    ...sql.matchAll(
      /SELECT\s+pg_temp\.patch_function\s*\(\s*'public\.set_standard_rate\(\s*jsonb\s*,\s*(?:timestamp\s+with\s+time\s+zone|timestamptz)\s*,\s*boolean\s*,\s*text\s*\)'::regprocedure([\s\S]*?)\)\s*;/gi
    ),
  ];
  assert.ok(setPatches.length >= 1, 'Must patch 4-arg public.set_standard_rate(jsonb, timestamp with time zone, boolean, text) preserving p_request_key');
  const setPatchCombined = setPatches.map(m => m[1]).join('\n');
  const trackWeightHits = [...setPatchCombined.matchAll(/\bi\.track_weight\b/gi)];
  assert.ok(trackWeightHits.length >= 2, 'set_standard_rate must filter on i.track_weight in both dry-run count and application loop');
});

test('read RPCs: all 6 read RPCs expose track_weight (item_track_weight in get_item_storage_prices)', () => {
  const { sql } = findItemTrackWeightMigration();

  for (const name of ['search_items_autocomplete', 'get_items', 'get_item']) {
    const fnPattern = new RegExp(`CREATE\\s+OR\\s+REPLACE\\s+FUNCTION\\s+public\\.${escapeRegExp(name)}\\s*\\(`, 'i');
    const block = sliceBetween(sql, fnPattern, /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+|SELECT\s+pg_temp\.patch_function/i, `public.${name}`);
    assert.match(block, /'+track_weight'+\s*,\s*(?:\w+\.)?track_weight\b/i, `public.${name} must include 'track_weight', track_weight`);
  }

  const grnItemRatesBlock = sliceBetween(
    sql,
    /CREATE\s+OR\s+REPLACE\s+FUNCTION\s+public\.get_grn_item_rates\s*\(\s*p_grn_id\s+uuid\s*\)/i,
    /CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+|SELECT\s+pg_temp\.patch_function/i,
    'public.get_grn_item_rates'
  );
  assert.match(grnItemRatesBlock, /LEFT\s+JOIN\s+(?:public\.)?items\s+i\s+ON\s+i\.id\s*=\s*grt\.item_id/i, 'get_grn_item_rates must LEFT JOIN public.items i');
  assert.match(grnItemRatesBlock, /'track_weight'\s*,\s*COALESCE\s*\(\s*i\.track_weight\s*,\s*true\s*\)/i, 'get_grn_item_rates must expose track_weight');

  const grnDetailsPatch = sql.match(
    /SELECT\s+pg_temp\.patch_function\s*\(\s*'public\.get_grn_details\(\s*uuid\s*\)'::regprocedure([\s\S]*?)\)\s*;/i
  );
  assert.ok(grnDetailsPatch, 'Must patch public.get_grn_details(uuid) via pg_temp.patch_function');
  assert.match(grnDetailsPatch[1], /'+track_weight'+\s*,\s*(?:COALESCE\s*\(\s*)?i\.track_weight\b/i, 'get_grn_details item_details must include track_weight');

  const storagePricesPatch = sql.match(
    /SELECT\s+pg_temp\.patch_function\s*\(\s*'public\.get_item_storage_prices\(\s*jsonb\s*,\s*text\s*,\s*text\s*,\s*integer\s*,\s*integer\s*\)'::regprocedure([\s\S]*?)\)\s*;/i
  );
  assert.ok(storagePricesPatch, 'Must patch public.get_item_storage_prices(...) via pg_temp.patch_function');
  assert.match(storagePricesPatch[1], /'+item_track_weight'+\s*,\s*COALESCE\s*\(\s*i\.track_weight\s*,\s*true\s*\)/i, 'get_item_storage_prices must include item_track_weight');
});

test('cleanup & schema reload: drops pg_temp.patch_function after patches and calls NOTIFY pgrst, reload schema', () => {
  const { sql } = findItemTrackWeightMigration();
  const patchCalls = [...sql.matchAll(/(?:SELECT|PERFORM)\s+pg_temp\.patch_function\s*\(/gi)];
  assert.ok(patchCalls.length >= 3, 'Expected pg_temp.patch_function calls for set_standard_rate, get_grn_details, and get_item_storage_prices');

  const lastPatchPos = patchCalls[patchCalls.length - 1].index;
  const dropTempMatches = [...sql.matchAll(/DROP\s+FUNCTION\s+(?:IF\s+EXISTS\s+)?pg_temp\.patch_function\s*\([^)]*\)\s*;/gi)];
  const notifyMatch = sql.match(/NOTIFY\s+pgrst\s*,\s*'reload schema'\s*;/i);

  assert.ok(dropTempMatches.length >= 1, 'Must clean up pg_temp.patch_function with DROP FUNCTION');
  const lastDropTemp = dropTempMatches[dropTempMatches.length - 1];
  assert.ok(notifyMatch, "Must end with NOTIFY pgrst, 'reload schema';");
  assert.ok(lastDropTemp.index > lastPatchPos, 'pg_temp.patch_function drop must come after all patch calls');
  assert.ok(lastDropTemp.index < notifyMatch.index, 'pg_temp.patch_function drop must come before NOTIFY pgrst');
});

test('owner exception: functions/print-grn-preprinted/index.ts does not mention track_weight', () => {
  const preprinted = readFileSync(join(root, 'functions', 'print-grn-preprinted', 'index.ts'), 'utf8');
  assert.ok(preprinted.length > 0, 'functions/print-grn-preprinted/index.ts must exist');
  assert.equal(/\btrack_weight\b/i.test(preprinted), false, 'print-grn-preprinted/index.ts must NOT mention track_weight');
});
