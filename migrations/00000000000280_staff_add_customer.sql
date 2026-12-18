-- Migration 280: staff add a customer from the GRN's "Select sender" (topic "staff_add_customer", WH-643).
--
-- The grant itself is authorize_rpc's staff entry for create_customer in migrations/definitions/00_authorize_rpc.sql (a definition file, not a
-- migration; setup applies it after the numbered files whenever it changed). create_customer is unchanged: its own role test,
-- is_admin_or_supervisor(), already admits staff. This file gives the change a schema number, which clients read (schemaHead) to know that the
-- server lets staff add a customer. Its only effect in the database is the function's description.
COMMENT ON FUNCTION public.create_customer(character varying, character varying, character varying, text, character varying, character varying,
  character varying, character varying, character varying, character varying, character varying, character varying, text[], text[]) IS
  'Adds a customer. Active administrators, supervisors and staff (warehouse_security.authorize_rpc); customer accounts are refused.';
