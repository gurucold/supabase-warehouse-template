-- WH-605 follow-up (migration: per-unit lines say track_weight): every read RPC that returns a line's weight also says whether the
-- lot's item tracks weight, so the app can hide the stored weight of a line whose item is per-unit (items.track_weight = false;
-- lines saved before the switch keep their stored weight, history is never rewritten).
--
--  * Key `track_weight` (boolean, COALESCE(items.track_weight, true) by the lot's item_id; no item -> true) is added on the same
--    JSON object that carries the line's weight; in get_customer_stock_summary the key is `item_track_weight`, beside `item_weight`.
--  * Patched (keys only; no signature, grant or other behaviour change): get_all_grn_items, get_customer_grn_items,
--    get_dispatch_details, get_dispatch_list_with_items, get_all_dispatch_items, get_customer_dispatch_list,
--    get_customer_dispatch_items, get_recent_dispatched_orders, get_invoice_items_detailed, build_invoice_form_lines,
--    get_customer_stock_summary, get_order_with_items, get_orders_list, search_customer_items_for_order,
--    get_customer_items_for_order_selection.
--  * get_invoice_data and get_invoice_detail are full definition files (migrations/definitions/) and carry the key there.
--  * get_customer_order answers no line weight: not touched.
--
-- Single-session safe: pg_temp.patch_function is dropped before NOTIFY pgrst, 'reload schema'.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    IF position(p_old[i] IN p_new[i]) > 0 THEN
      RAISE EXCEPTION '%: the replacement of marker % contains the marker', p_function, i;
    END IF;
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- get_all_grn_items
SELECT pg_temp.patch_function('public.get_all_grn_items(timestamp with time zone,timestamp with time zone,jsonb,text,text,integer,integer)'::regprocedure, ARRAY[
$m$                grt.weight,
                grt.rack,$m$,
$m$                        ''weight'', weight,
                        ''rack'', rack,$m$
], ARRAY[
$m$                grt.weight,
                COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true) AS track_weight,
                grt.rack,$m$,
$m$                        ''weight'', weight,
                        ''track_weight'', track_weight,
                        ''rack'', rack,$m$
]);

-- get_customer_grn_items
SELECT pg_temp.patch_function('public.get_customer_grn_items(uuid,timestamp with time zone,timestamp with time zone,jsonb,text,text,integer,integer)'::regprocedure, ARRAY[
$m$          'weight', page.weight,
          'rack', page.rack,$m$
], ARRAY[
$m$          'weight', page.weight,
          'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = page.item_id), true),
          'rack', page.rack,$m$
]);

-- get_dispatch_details
SELECT pg_temp.patch_function('public.get_dispatch_details(uuid)'::regprocedure, ARRAY[
$m$                                            'weight', grt.weight,
                                            'rack', grt.rack,$m$
], ARRAY[
$m$                                            'weight', grt.weight,
                                            'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
                                            'rack', grt.rack,$m$
]);

-- get_dispatch_list_with_items
SELECT pg_temp.patch_function('public.get_dispatch_list_with_items(uuid,jsonb,text,text,integer,integer,boolean)'::regprocedure, ARRAY[
$m$''weight'', grt.weight, ''gr_no'', gr.gr_no,$m$
], ARRAY[
$m$''weight'', grt.weight, ''track_weight'', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true), ''gr_no'', gr.gr_no,$m$
]);

-- get_all_dispatch_items
SELECT pg_temp.patch_function('public.get_all_dispatch_items(timestamp with time zone,timestamp with time zone,jsonb,text,text,integer,integer)'::regprocedure, ARRAY[
$m$                    ''weight'', grt.weight,
                    ''rack'', grt.rack,$m$
], ARRAY[
$m$                    ''weight'', grt.weight,
                    ''track_weight'', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
                    ''rack'', grt.rack,$m$
]);

-- get_customer_dispatch_list
SELECT pg_temp.patch_function('public.get_customer_dispatch_list(uuid,integer,integer,boolean)'::regprocedure, ARRAY[
$m$          'weight', grt.weight,
          'gr_no', gr.gr_no,$m$
], ARRAY[
$m$          'weight', grt.weight,
          'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
          'gr_no', gr.gr_no,$m$
]);

-- get_customer_dispatch_items
SELECT pg_temp.patch_function('public.get_customer_dispatch_items(uuid,timestamp with time zone,timestamp with time zone,jsonb,text,text,integer,integer)'::regprocedure, ARRAY[
$m$                'weight', grt.weight,
                'packaging', grt.packaging,$m$
], ARRAY[
$m$                'weight', grt.weight,
                'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = grt.item_id), true),
                'packaging', grt.packaging,$m$
]);

-- get_recent_dispatched_orders
SELECT pg_temp.patch_function('public.get_recent_dispatched_orders(integer,integer)'::regprocedure, ARRAY[
$m$                    'weight', grt.weight,
                    'grn_qty', grt.qty,$m$
], ARRAY[
$m$                    'weight', grt.weight,
                    'track_weight', COALESCE(i.track_weight, true),
                    'grn_qty', grt.qty,$m$
]);

-- get_invoice_items_detailed
SELECT pg_temp.patch_function('public.get_invoice_items_detailed(uuid)'::regprocedure, ARRAY[
$m$        'weight', line.weight,
        'packaging', line.catalog_packaging,$m$,
$m$          'weight', line.weight,
          'packaging', line.grn_packaging$m$,
$m$      CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_weight ELSE grt.weight END AS weight,
      CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_packaging ELSE grt.packaging END AS grn_packaging,$m$
], ARRAY[
$m$        'weight', line.weight,
        'track_weight', line.track_weight,
        'packaging', line.catalog_packaging,$m$,
$m$          'weight', line.weight,
          'track_weight', line.track_weight,
          'packaging', line.grn_packaging$m$,
$m$      CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_weight ELSE grt.weight END AS weight,
      COALESCE(catalog.track_weight, true) AS track_weight,
      CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_packaging ELSE grt.packaging END AS grn_packaging,$m$
]);

-- build_invoice_form_lines
SELECT pg_temp.patch_function('public.build_invoice_form_lines(uuid,text)'::regprocedure, ARRAY[
$m$                   'grn_items_weight', l.weight,
                   'grn_items_pricing_mode', v_grn_pricing_mode,$m$
], ARRAY[
$m$                   'grn_items_weight', l.weight,
                   'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = l.item_id), true),
                   'grn_items_pricing_mode', v_grn_pricing_mode,$m$
]);

-- get_customer_stock_summary
SELECT pg_temp.patch_function('public.get_customer_stock_summary(uuid)'::regprocedure, ARRAY[
$m$                                'item_weight', gt2.weight,
                                'rack', gt2.rack,
                                'packaging', gt2.packaging,
                                'package_mark', gt2.package_mark
                            ) ORDER BY g2.date DESC$m$,
$m$                                'item_weight', gt2.weight,
                                'rack', gt2.rack,
                                'packaging', gt2.packaging,
                                'package_mark', gt2.package_mark,
                                'emptied_date', ($m$
], ARRAY[
$m$                                'item_weight', gt2.weight,
                                'item_track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = gt2.item_id), true),
                                'rack', gt2.rack,
                                'packaging', gt2.packaging,
                                'package_mark', gt2.package_mark
                            ) ORDER BY g2.date DESC$m$,
$m$                                'item_weight', gt2.weight,
                                'item_track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = gt2.item_id), true),
                                'rack', gt2.rack,
                                'packaging', gt2.packaging,
                                'package_mark', gt2.package_mark,
                                'emptied_date', ($m$
]);

-- get_order_with_items
SELECT pg_temp.patch_function('public.get_order_with_items(uuid)'::regprocedure, ARRAY[
$m$            'grn_items_weight', oi.grn_items_weight,
            'grn_items_image_url', oi.grn_items_image_url,$m$
], ARRAY[
$m$            'grn_items_weight', oi.grn_items_weight,
            'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = oi.grn_items_item_id), true),
            'grn_items_image_url', oi.grn_items_image_url,$m$
]);

-- get_orders_list
SELECT pg_temp.patch_function('public.get_orders_list(uuid,text,boolean,uuid,integer,integer,text)'::regprocedure, ARRAY[
$m$'grn_items_weight', oi.grn_items_weight, 'grn_items_image_url',$m$
], ARRAY[
$m$'grn_items_weight', oi.grn_items_weight, 'track_weight', COALESCE((SELECT i.track_weight FROM public.items i WHERE i.id = oi.grn_items_item_id), true), 'grn_items_image_url',$m$
]);

-- search_customer_items_for_order
SELECT pg_temp.patch_function('public.search_customer_items_for_order(text,uuid,text,integer,integer,integer,uuid,numeric,numeric)'::regprocedure, ARRAY[
$m$                    'weight', grt.weight,
                    'trl_img_url', grt.trl_img_url,$m$
], ARRAY[
$m$                    'weight', grt.weight,
                    'track_weight', COALESCE(i.track_weight, true),
                    'trl_img_url', grt.trl_img_url,$m$
]);

-- get_customer_items_for_order_selection
SELECT pg_temp.patch_function('public.get_customer_items_for_order_selection(uuid,integer,integer,text,integer,character varying)'::regprocedure, ARRAY[
$m$            gt.weight,
            (SELECT storage_path FROM grn_images gi WHERE gi.grn_id = gr.id AND warehouse_security.grn_image_visible(gi.status, gi.uploaded_by) LIMIT 1) as image_url,$m$
], ARRAY[
$m$            gt.weight,
            COALESCE(i.track_weight, true) AS track_weight,
            (SELECT storage_path FROM grn_images gi WHERE gi.grn_id = gr.id AND warehouse_security.grn_image_visible(gi.status, gi.uploaded_by) LIMIT 1) as image_url,$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
NOTIFY pgrst, 'reload schema';
