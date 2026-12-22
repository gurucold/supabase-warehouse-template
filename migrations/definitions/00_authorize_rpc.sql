-- warehouse_security.authorize_rpc: the definition setup applies after the numbered migrations whenever this file's checksum changes
-- (scripts/migration-plan.mjs, table warehouse_migrations.definitions). Edit the function here, never in a new migration.
-- Starts as the function migrations 000 to 126 leave (the numbered files that patched it stay as they are, never edited).
CREATE OR REPLACE FUNCTION warehouse_security.authorize_rpc(rpc text, args jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public'
AS $function$
DECLARE role_name text := warehouse_security.active_role(); customer uuid; other_customer uuid; document uuid;
  removable boolean;
BEGIN
  IF auth.jwt()->>'role' = 'service_role' THEN RETURN; END IF;
  IF role_name IS NULL THEN RAISE EXCEPTION 'Active account required' USING ERRCODE = '42501'; END IF;
  -- The phone's copy (WH-297): every active role; the bodies decide the entities and rows by role and customer.
  IF rpc IN ('get_sync_start','get_sync_page','get_sync_changes','get_sync_checksums') THEN RETURN; END IF;
  -- User management: administrators, and supervisors for other people who are
  -- not administrators. The four bodies refuse a supervisor who targets an
  -- administrator or the own profile, or who grants the administrator role.
  IF rpc IN ('update_user_role','update_user_status','assign_customer_to_user','remove_customer_assignment','list_user_sessions') THEN
    IF role_name NOT IN ('admin','supervisor') THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE = '42501'; END IF;
    RETURN;
  END IF;
  -- Central identity (migration 49), sensor settings (migration 74), service accounts
  -- (migration 78), the numbering rules (migration 127), the charging rule (migration 164) and the Record payments switch
  -- (migration 172), and the pairing codes and server alerts of a local-only facility (migration 170): administrators only.
  IF rpc IN ('clear_user_central_identity','update_sensor_device','set_service_account','set_document_numbering',
             'get_charging_rule','set_charging_rule','set_record_payments',
             -- The ledger names of the accountant export (migration 203, WH-158).
             'get_accountant_ledgers','set_accountant_ledgers',
             'make_pairing_code','get_server_alerts',
             -- The connection history (migration 188, WH-177): the per-day figures of the phones' gaps.
             'get_connection_history',
             -- The facility's legal settings for the app's terms and privacy pages (migration 199, WH-140).
             'set_facility_legal') THEN
    IF role_name <> 'admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE = '42501'; END IF;
    RETURN;
  END IF;
  -- The facility's GST details (migration 173): administrators only. set_item_gst_treatment (migration 173) is for administrators and
  -- supervisors, like the rates: the line below admits them, and staff and customers are refused by the final ELSE.
  IF rpc IN ('get_gst_details','set_gst_details') THEN
    IF role_name <> 'admin' THEN RAISE EXCEPTION 'Administrator required' USING ERRCODE = '42501'; END IF;
    RETURN;
  END IF;
  -- What every customer owes (migration 176): administrators and supervisors only. A customer's statement (migration 176):
  -- administrators, supervisors and a customer account for its own customers (the get_customer_% rule below); staff never.
  -- One customer's dues (WH-311, get_customer_dues_for): the same audience as the list.
  IF rpc IN ('get_customer_dues','get_customer_dues_for') AND role_name NOT IN ('admin','supervisor') THEN
    RAISE EXCEPTION 'Administrator or supervisor required' USING ERRCODE = '42501';
  END IF;
  -- The accountant pack (migration 204, WH-158): administrators and supervisors only.
  IF rpc = 'get_accountant_pack' AND role_name NOT IN ('admin','supervisor') THEN
    RAISE EXCEPTION 'Administrator or supervisor required' USING ERRCODE = '42501';
  END IF;
  IF rpc = 'get_customer_statement' AND role_name NOT IN ('admin','supervisor','customer') THEN
    RAISE EXCEPTION 'Customer access denied' USING ERRCODE = '42501';
  END IF;
  -- Administrators and supervisors: every other RPC, among them cancel_invoice (migration 134; keeps the invoice on record) and
  -- delete_invoice (migration 146; removes it, administrators and supervisors only), record_payment, update_payment and
  -- delete_payment (migration 172), set_rack_presets (migration 131) and the rest of the management RPCs. Staff and
  -- customers are refused by the lists and the final ELSE below.
  IF role_name IN ('admin','supervisor') THEN RETURN; END IF;
  -- Approved document RPCs only; no shared ownership or table-policy change.
  IF role_name = 'staff' AND rpc IN (
    'save_grn','update_grn','check_grn_exists','get_next_grn_number',
    -- The day's count of register pages read from a photo (migration 288, WH-706): whoever may create a GRN.
    'register_photo_check','register_photo_take',
    -- A lot's rack and package mark from its row (topic "lot rack and mark change"); a customer account stays refused by the final ELSE.
    'set_lot_rack_and_mark',
    -- Edit GRN by field changes (topic "edit GRN by field changes", WH-303), as update_grn. The replaced-entries list and "mark checked"
    -- are not here: administrators and supervisors pass the line above and their bodies refuse a supervisor.
    'apply_grn_changes',
    -- The holding list (topics "hand over held items" and "held outcome seen", WH-304): staff hand over their own refused items and
    -- see their outcome. The list, the item and the decision are for administrators and supervisors (the line above them) and are
    -- refused to staff and customer accounts by the final ELSE, as get_grn_number_clashes (WH-693, the GRN number clash notices) is.
    'hold_items','mark_held_item_seen',
    -- The photos of a held item (topic "held item photos", WH-304): the body lets only the item's recorder, or the administrator who moved it.
    'register_held_photo_upload','confirm_held_photo_upload','mark_held_photo_missing',
    'get_all_grn_items','get_grn_list','get_grn_details',
    -- The next GRN, dispatch or invoice number under the facility's rule (migration 127); the rules are read by supervisors and above.
    'suggest_document_number',
    -- The rack presets of the GRN item form (migration 131); changing them is for administrators and supervisors, which the lines above admit.
    'get_rack_presets',
    -- The items of a GRN being entered that have no default rate yet (migration 133); no figure is returned.
    'get_items_without_rate',
    -- Adding an item from the GRN items step (migration 145): the body gives staff an active item with no rate and refuses a rate or p_active false.
    'create_item',
    -- Adding a customer from the GRN's Select sender (topic "staff_add_customer", WH-643): the same checks as a manager's; editing,
    -- deactivating, deleting and assigning a customer stay refused to staff by the final ELSE.
    'create_customer',
    -- The GRN edit form's version and locks (migration 121); customers stay refused by the final ELSE.
    'get_grn_edit_state','get_grn_item_dispatches',
    -- The same for all lots of a GRN in one answer (migration 320, WH-766).
    'get_grn_dispatches',
    'get_grn_prefixes_with_stock','get_all_grn_activity',
    'get_customer_grn_activity','get_customer_grn_items',
    'get_customer_grns_with_stock_dispatch_sorted',
    'search_customers','get_supervisors','get_vehicle_suggestions',
    -- Similar customer names when search_customers finds none (topic "similar_customer_names", WH-647): the same callers as
    -- search_customers; a customer account stays refused by the final ELSE.
    'search_similar_customers',
    -- A customer's five most recent different vehicles from their own dispatches (topic "dispatch recent vehicles", WH-444).
    'get_recent_vehicles',
    'register_grn_image_upload','confirm_grn_image_upload','mark_grn_photo_missing',
    'cancel_grn_image_upload','upload_grn_image',
    'register_dispatch_image_upload','confirm_dispatch_image_upload',
    'cancel_dispatch_image_upload',
    'create_dispatch_with_stock_check','update_dispatch_smart',
    -- The order effect of a dispatch or GRN save, told before it is made (migration 128).
    'preview_create_dispatch','preview_update_dispatch','preview_update_grn',
    'check_dispatch_exists','get_next_dispatch_number','get_dispatch_autocomplete',
    'get_dispatch_details','get_dispatch_list_with_items',
    'get_all_dispatch_items','get_all_dispatch_activity','get_customer_dispatch_list',
    'get_customer_dispatch_items','get_recent_dispatched_orders',
    -- What became of a save whose answer was lost (migration 120).
    'get_submission_result',
    'save_invoice','update_invoice','get_next_invoice_number',
    -- Whether a bill can be made yet (GST details saved with a GSTIN; migration 206).
    'can_make_bills',
    'get_invoiceable_grns','get_invoices_list','get_invoice_data','get_invoice_detail',
    'get_invoice_items_detailed','get_customer_invoice_summary',
    'generate_invoice_data_for_grn_with_pricing',
    -- Which document(s) the chosen lines make, for the invoice form's review step (migration 173).
    'preview_invoice_documents',
    -- Orders and queue (user decision, 2026-10-09).
    'get_orders_list','get_order_with_items','get_or_create_cart',
    'add_item_to_order','update_order_item_quantity','remove_item_from_order',
    'search_customer_items_for_order',
    'get_customer_items_for_order_selection','get_order_change_log',
    -- The customer's order read without making one (migration 128).
    'get_customer_order',
    -- Reports the app shows to staff (owner decision, 2026-10-11).
    'get_all_stock_summary','get_customer_stock_summary',
    'get_all_customer_activity_summary','get_customer_activity_detail',
    'get_customer_dispatch_activity','get_stock_aging_report','get_item_wise_stock_list',
    -- Item pricing is for administrators and supervisors (migration 90); staff keep
    -- only the rates a GRN is invoiced at (migration 88, below).
    -- The rate of each line of a GRN (migration 88).
    'get_grn_item_rates',
    -- Sensors (owner decision, 2026-10-11).
    'get_sensor_polling_data','get_sensor_history',
    -- The hourly summary kept 24 months (migration 136).
    'get_sensor_hourly',
    -- One sensor (migration 74).
    'get_sensor_device',
    -- The print "View jobs" sheet (migration 123); customers stay refused by the final ELSE.
    'get_print_jobs'
  ) THEN RETURN; END IF;
  -- Photo removal in the edit forms (owner decision, 2026-10-11): a photo of a
  -- receipt or dispatch that staff can open for editing, and that is confirmed
  -- or was registered by the caller. Another person's pending upload stays
  -- with that person, as for cancel_*_image_upload (migration 23).
  IF role_name = 'staff' AND rpc IN ('delete_grn_image','delete_dispatch_image') THEN
    IF rpc = 'delete_grn_image' THEN
      SELECT COALESCE(g.deleted_at IS NULL AND (i.status = 'confirmed' OR i.uploaded_by = public.get_current_user_profile_id()), false)
        INTO removable FROM public.grn_images i JOIN public.goodsreceived g ON g.id = i.grn_id
        WHERE i.id = (args->>'p_image_id')::uuid;
    ELSE
      SELECT COALESCE(d.deleted_at IS NULL AND (i.status = 'confirmed' OR i.uploaded_by = public.get_current_user_profile_id()), false)
        INTO removable FROM public.dispatch_images i JOIN public.dispatch d ON d.id = i.dispatch_id
        WHERE i.id = (args->>'p_image_id')::uuid;
    END IF;
    -- An unknown id is answered by the function itself ("not found").
    IF removable IS FALSE THEN RAISE EXCEPTION 'Staff access required' USING ERRCODE = '42501'; END IF;
    RETURN;
  END IF;

  -- revoke_session (migration 140): any signed-in account may sign out its own device; the body also lets an administrator or a supervisor act.
  IF rpc IN ('get_items','get_item','search_items_autocomplete','get_orders_list','delete_user_account','revoke_session') THEN RETURN; END IF;
  -- A phone hands over its connection gap notes (migration 188, WH-177): any signed-in account, for its own device.
  IF rpc = 'submit_connection_notes' THEN RETURN; END IF;
  -- A phone names its own session when it has no name yet (WH-411): any signed-in account, for its own session.
  -- Any signed-in account lists its own unexpired sessions (WH-432); list_own_sessions() reads auth.uid() and takes no user id.
  IF rpc IN ('set_session_device_name','list_own_sessions') THEN RETURN; END IF;
  -- The GRN list's close names and dropdown (migration 283, WH-652): any signed-in account; the body gives each account only the
  -- customers and items it may see (a customer account its own customers and the items of its own GRNs).
  IF rpc = 'search_grn_names' THEN RETURN; END IF;
  -- A customer account's own dispatches by page, with search, filter and sort (migration 320, WH-766): the body reads the account's own
  -- customers only and refuses any other. Staff use get_dispatch_list_with_items and stay refused by the final ELSE.
  IF rpc = 'get_own_dispatch_list' AND role_name = 'customer' THEN RETURN; END IF;
  -- The temperature report and its sensor chooser (migration 187, WH-157): staff and customer accounts too, for every sensor (owner,
  -- 2026-11-11), with no customer-ownership check. Every other sensor read stays refused to customers by the final ELSE.
  IF rpc IN ('get_temperature_report','get_sensor_report_devices') AND role_name IN ('staff','customer') THEN RETURN; END IF;
  -- get_stock_aging_report and get_item_wise_stock_list: with a customer id
  -- they are that customer's report; without one they are the all-customers
  -- report, which no customer account may run.
  IF rpc LIKE 'get_customer_%' OR rpc IN ('search_customer_items_for_order','get_or_create_cart',
      'get_stock_aging_report','get_item_wise_stock_list') THEN
    customer := COALESCE(args->>'p_customer_id', args->>'p_customer_uuid')::uuid;
  ELSIF rpc IN ('get_grn_details','get_grn_item_dispatches','get_grn_dispatches','get_grn_item_rates') THEN
    IF args ? 'p_grn_item_id' THEN
      SELECT g.customer_id INTO customer FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id=t.gr_id WHERE t.id=(args->>'p_grn_item_id')::uuid;
    ELSE SELECT customer_id INTO customer FROM public.goodsreceived WHERE id=(args->>'p_grn_id')::uuid; END IF;
  ELSIF rpc = 'get_dispatch_details' THEN
    SELECT customer_id INTO customer FROM public.dispatch WHERE id=(args->>'p_dispatch_id')::uuid;
  ELSIF rpc IN ('get_invoice_data','get_invoice_detail','get_invoice_items_detailed') THEN
    SELECT customer_id INTO customer FROM public.invoice WHERE id=(args->>'p_invoice_id')::uuid;
  ELSIF rpc IN ('get_order_with_items','add_item_to_order',
                'update_order_item_quantity','remove_item_from_order','get_order_change_log') THEN
    document := COALESCE(args->>'p_order_id', args->>'p_cart_id')::uuid;
    IF rpc IN ('update_order_item_quantity','remove_item_from_order') THEN
      SELECT order_id INTO document FROM public.order_items WHERE id=(args->>'p_order_item_id')::uuid;
      -- A line that no longer exists (used up by a dispatch, removed on another phone) acts on nothing: the
      -- function answers "Order item not found" instead of "Customer access denied" (migration 120). A line
      -- that exists is still checked against its customer below.
      IF NOT FOUND THEN RETURN; END IF;
    END IF;
    SELECT customer_id INTO customer FROM public.orders WHERE id=document;
    -- Migration 128: the first line makes the order, so add_item_to_order may name the customer instead of an order.
    IF rpc = 'add_item_to_order' AND document IS NULL THEN
      customer := (args->>'p_customer_id')::uuid;
    END IF;
    -- History may be requested for one customer instead of one order.
    IF rpc = 'get_order_change_log' AND document IS NULL THEN
      customer := (args->>'p_customer_id')::uuid;
    END IF;
    IF rpc = 'add_item_to_order' THEN
      SELECT g.customer_id INTO other_customer FROM public.goodsreceived_trl t JOIN public.goodsreceived g ON g.id=t.gr_id WHERE t.id=(args->>'p_grn_item_id')::uuid;
      IF other_customer IS DISTINCT FROM customer THEN RAISE EXCEPTION 'Item belongs to another customer' USING ERRCODE = '42501'; END IF;
    END IF;
  ELSE
    RAISE EXCEPTION 'Staff access required' USING ERRCODE = '42501';
  END IF;
  IF customer IS NULL OR NOT warehouse_security.owns_customer(customer) THEN
    RAISE EXCEPTION 'Customer access denied' USING ERRCODE = '42501';
  END IF;
END $function$;

REVOKE ALL ON FUNCTION warehouse_security.authorize_rpc(text,jsonb) FROM PUBLIC, anon, authenticated, service_role;
