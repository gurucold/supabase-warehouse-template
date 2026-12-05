-- WH-87, topic "items_packaging_key_service_role". Named by topic; its number is taken when the work is assembled for main. It needs
-- migration 144 (items_name_packaging_key) before it.
-- The unique index on public.items evaluates warehouse_security.packaging_key as the writing role. service_role (GRANT ALL on the
-- table) writes directly, and 144 revoked the function from PUBLIC, so adding an item, or changing its name or word, failed with
-- "permission denied for function packaging_key". The same case as document_number_sort_key in migration 125.
-- EXECUTE for service_role only, and no USAGE on schema warehouse_security: the index holds the function by its id, so service_role
-- still cannot call it, or anything else in that schema, by name. The function is SECURITY INVOKER, reads no table and uses pg_catalog
-- only. No other role needs it: anon and authenticated cannot write public.items, and the item RPCs and imports run as supabase_admin.
GRANT EXECUTE ON FUNCTION warehouse_security.packaging_key(text) TO service_role;
