-- A customer account's own GRN opens from the expanded card of its dispatch list (WH-563): topic "customer dispatch list items carry
-- grn id". public.get_customer_dispatch_list sent each item's gr_no and grn_item_id but not the GRN's id, so the app had nothing to
-- link to and showed plain text.
--
-- public.get_customer_dispatch_list(uuid, integer, integer, boolean): each dispatches[].items[] entry gains grn_id, for every line.
-- Whether the caller may open that GRN is still said by can_open_grn (WH-551, migration 270); a GRN of a customer the account does not
-- hold carries its id with can_open_grn false, as get_dispatch_details does.
--
-- A field is only added; the signature, grants and who may call the function are unchanged. Patched by text with a marker count; a
-- function that already carries this change (its 'WH-563' comment) is left alone, so a second run changes nothing. No role, table or
-- column changes.

DO $patch$
DECLARE
  v_function regprocedure := 'public.get_customer_dispatch_list(uuid, integer, integer, boolean)'::regprocedure;
  v_def text := pg_get_functiondef(v_function);
  v_old text := $m$          'grn_item_id', grt.id,
$m$;
  v_new text := $m$          'grn_item_id', grt.id,
          -- WH-563: the GRN's id, for the link to it.
          'grn_id', gr.id,
$m$;
  v_count integer;
BEGIN
  IF position('WH-563' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  v_count := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  IF v_count <> 1 THEN
    RAISE EXCEPTION '%: expected the marker once, found % times', v_function, v_count;
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END
$patch$;

NOTIFY pgrst, 'reload schema';
