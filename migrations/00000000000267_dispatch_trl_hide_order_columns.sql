-- A customer account is never sent another customer's money or stock (WH-549, Product 2026-12-07; WH-539 rule): topic
-- "dispatch_trl hides order columns from direct reads". A direct dispatch of customer X's lot made for customer Y (WH-537)
-- consumes X's open order and records source_order_item_id and cart_quantity_consumed on Y's dispatch_trl row. Because
-- authenticated held table-wide SELECT on public.dispatch_trl (with RLS by the dispatch's customer), Y's customer account
-- could read those two columns directly and learn X's open order line and consumed quantity.
--
-- Replacing table-wide SELECT for authenticated with column-level SELECT (id, gr_id, gr_trl_id, disp_id, disp_qty,
-- source_type) prevents customer accounts and any direct PostgREST read as authenticated from reading source_order_item_id
-- and cart_quantity_consumed (exact pattern used on public.invoice). service_role and supabase_admin (SECURITY DEFINER RPCs)
-- keep full access so staff answers and order bookkeeping are unchanged.
--
-- Idempotent on rerun. No roles, tables, policies or functions changed.

REVOKE SELECT ON TABLE public.dispatch_trl FROM authenticated;
GRANT SELECT (id, gr_id, gr_trl_id, disp_id, disp_qty, source_type)
  ON TABLE public.dispatch_trl TO authenticated;

NOTIFY pgrst, 'reload schema';
