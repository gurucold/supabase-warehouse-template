-- WH-87, topic items_packaging_key_service_role: service_role writes to public.items (the unique index on (name, packaging_key(packaging))
-- runs the function as the writing role). Only EXECUTE is granted; no schema USAGE, so the function cannot be called by name.
\set ON_ERROR_STOP on
BEGIN;
-- 4. No other role gained EXECUTE; service_role has it.
DO $$
BEGIN
  IF NOT has_function_privilege('service_role','warehouse_security.packaging_key(text)','EXECUTE') THEN RAISE EXCEPTION 'service_role lacks EXECUTE on packaging_key'; END IF;
  IF has_function_privilege('anon','warehouse_security.packaging_key(text)','EXECUTE') THEN RAISE EXCEPTION 'anon must not have EXECUTE on packaging_key'; END IF;
  IF has_function_privilege('authenticated','warehouse_security.packaging_key(text)','EXECUTE') THEN RAISE EXCEPTION 'authenticated must not have EXECUTE on packaging_key'; END IF;
  IF has_schema_privilege('service_role','warehouse_security','USAGE') THEN RAISE EXCEPTION 'service_role must not have USAGE on warehouse_security'; END IF;
END $$;

SET LOCAL ROLE service_role;
-- 1. Insert and rename succeed.
INSERT INTO public.items(name, packaging) VALUES ('Pkgkey Grant Item', 'Box');
UPDATE public.items SET name = 'Pkgkey Grant Item Renamed' WHERE name = 'Pkgkey Grant Item' AND packaging = 'Box';
DO $$
BEGIN
  IF (SELECT count(*) FROM public.items WHERE name = 'Pkgkey Grant Item Renamed' AND packaging = 'Box') <> 1 THEN RAISE EXCEPTION 'service_role insert/rename on items failed'; END IF;
  IF (SELECT count(*) FROM public.items WHERE name = 'Pkgkey Grant Item') <> 0 THEN RAISE EXCEPTION 'rename left the old name'; END IF;
END $$;

-- 2. A duplicate name + packaging is still refused with a unique violation (23505), not a permission error.
DO $$
BEGIN
  INSERT INTO public.items(name, packaging) VALUES ('Pkgkey Grant Item Renamed', 'Box');
  RAISE EXCEPTION 'duplicate name and packaging was accepted';
EXCEPTION WHEN unique_violation THEN
  IF SQLERRM NOT LIKE '%items_name_packaging_key%' THEN RAISE EXCEPTION 'unique violation from the wrong index: %', SQLERRM; END IF;
END $$;

-- 3. Calling the function by name is still refused: no USAGE on the schema (42501).
DO $$
BEGIN
  PERFORM warehouse_security.packaging_key('Box');
  RAISE EXCEPTION 'service_role could call warehouse_security.packaging_key by name';
EXCEPTION WHEN insufficient_privilege THEN
  IF SQLERRM NOT LIKE 'permission denied for schema warehouse_security%' THEN RAISE EXCEPTION 'refused for the wrong reason: %', SQLERRM; END IF;
END $$;
RESET ROLE;
ROLLBACK;
\echo 'Items packaging key service_role grant checks passed.'
