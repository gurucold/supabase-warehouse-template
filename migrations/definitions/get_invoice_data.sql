-- public.get_invoice_data: the definition setup applies after the numbered migrations whenever this file's checksum changes
-- (scripts/migration-plan.mjs, table warehouse_migrations.definitions). Edit the function here, never in a new migration.
-- Starts as the function migrations 000 to 126 leave (the numbered files that patched it stay as they are, never edited).
CREATE OR REPLACE FUNCTION public.get_invoice_data(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
AS $function$
    DECLARE
        v_user_role text;
        v_user_id uuid;
        v_invoice_header record;
        v_invoice_items jsonb[];
        v_item_record record;
        v_result jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_invoice_data',jsonb_build_object('p_invoice_id',p_invoice_id));
        SELECT id, role INTO v_user_id, v_user_role
        FROM user_profiles
        WHERE auth_user_id = auth.uid();

        IF v_user_role NOT IN ('admin', 'supervisor', 'staff') AND auth.uid() IS NOT NULL THEN
            IF NOT EXISTS (
                SELECT 1 FROM invoice i
                JOIN users_customers_new ucn ON ucn.customer_id = i.customer_id
                JOIN customers live_c ON live_c.id = i.customer_id AND live_c.deleted_at IS NULL
                WHERE i.id = p_invoice_id
                AND ucn.user_profile_id = v_user_id
                AND ucn.active
            ) THEN
                RETURN jsonb_build_object(
                    'success', false,
                    'error', 'Access denied to this invoice'
                );
            END IF;
        END IF;

        SELECT
            i.id as invoice_id,
            i.inv_no as invoice_number,
            i.inv_prefix,
            warehouse_security.invoice_label(i.inv_prefix, i.inv_no) as invoice_label,
            i.inv_date as invoice_date,
            i.inv_fin_year,
            i.inv_fin_year || '-' || (i.inv_fin_year + 1) as financial_year,
            i.gr_id,
            i.gr_no,
            i.customer_id,
            i.customer_name as invoice_customer_name,
            i.inv_name,
            i.one_time_charge,
            i.labour,
            i.tax_amount,
            i.total,
            i.discount,
            i.is_auto_generated,
            i.pricing_mode,
            COALESCE(i.duration_mode, 'legacy') as duration_mode,
            i.charge_step_days,
            i.charge_minimum_days,
            i.total_rounding,
            i.notes,
            i.created_by,
            i.updated_at as invoice_updated_at,
            i.cancelled_at,
            i.cancel_reason,
            i.cancelled_by,
            i.import_batch_id IS NOT NULL AS imported,  -- Migration 191 (WH-180)
            (SELECT p.name FROM user_profiles p WHERE p.id = i.cancelled_by) as cancelled_by_name,

            c.address as customer_address,
            c.city as customer_city,
            c."firstName" as customer_firstName,
            c."lastName" as customer_lastName,
            c.mobile as customer_mobile,
            c.name as customer_name,
            c.pincode as customer_pincode,
            c.state as customer_state,
            c.telephone1 as customer_telephone1,
            c.telephone2 as customer_telephone2,
            c.gst as customer_gst,
            c.email as customer_email,
            c.active as customer_active,
            c.contact as customer_contact,
            c.pan as customer_pan,
            c.auto_invoice_generation as customer_auto_invoice_generation,
            c.created_at as customer_created_at,
            c.updated_at as customer_updated_at,

            gr.id as grn_id,
            gr.gr_no as grn_number,
            gr.registration as grn_registration,
            gr.date as grn_date,
            gr.sender_id as grn_sender_id,
            gr.sender_name as grn_sender_name,
            gr.customer_id as grn_customer_id,
            gr.customer_name as grn_customer_name,
            gr.supervisor_id as grn_supervisor_id,
            gr.supervisor_name as grn_supervisor_name,
            gr.note as grn_note,
            gr.leon as grn_leon,
            gr.out_of_stock as grn_out_of_stock,
            gr.invoiced as grn_invoiced,
            gr.gr_image_url,
            gr.created_by as grn_created_by,
            gr.updated_by as grn_updated_by,
            gr.created_at as grn_created_at,
            gr.updated_at as grn_updated_at,
            -- WH-183: the effective mode: the mode a cancelled invoice's lines kept (migration 178) when set, else the GRN's current one.
            COALESCE((SELECT k.kept_pricing_mode FROM invoice_trl k
                       WHERE k.invoice_id = i.id AND k.kept_pricing_mode IS NOT NULL LIMIT 1), gr.pricing_mode) as grn_pricing_mode,

            cb.name as created_by_name,
            cb.display_name as created_by_display_name,
            cb.role as created_by_role

        INTO v_invoice_header
        FROM invoice i
        JOIN customers c ON c.id = i.customer_id
        JOIN goodsreceived gr ON gr.id = i.gr_id
        LEFT JOIN user_profiles cb ON cb.id = i.created_by
        WHERE i.id = p_invoice_id
          AND i.deleted_at IS NULL;

        IF NOT FOUND THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'Invoice not found'
            );
        END IF;

        v_invoice_items := ARRAY[]::jsonb[];

        FOR v_item_record IN
            SELECT
                it.id as item_id,
                it.invoice_id,
                it.disp_trl_id,
                it.duration,
                it.no_of_days,
                it.charge,
                it.tax,
                it.labour_rate,
                it.issued_storage_amount,  -- Migration 191 (WH-180): an imported line's storage as issued
                -- Migration 143: a cancelled invoice's line that kept its details at cancel reads them; the copy wins.
                (it.details_kept_at IS NOT NULL OR dt.id IS NOT NULL) as details_available,

                dt.id as dispatch_item_id,
                dt.gr_id as dispatch_gr_id,
                dt.gr_trl_id as dispatch_gr_trl_id,
                dt.disp_id as dispatch_disp_id,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_disp_qty ELSE dt.disp_qty END as dispatch_quantity,

                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_disp_no ELSE d.disp_no END as dispatch_no,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_disp_date ELSE d.disp_date END as dispatch_date,
                it.kept_pricing_mode as kept_pricing_mode, -- WH-98 (migration 178): the GRN's mode when the invoice was cancelled

                grt.id as grn_item_id,
                grt.gr_id as grn_item_gr_id,
                grt.item_id as grn_item_item_id,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_item_name ELSE grt.item_name END as grn_item_name,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_packaging ELSE grt.packaging END as grn_item_packaging,
                grt.qty as grn_original_quantity,
                grt.stock as grn_current_stock,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_weight ELSE grt.weight END as grn_weight,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_rack WHEN it.marking_kept_at IS NOT NULL THEN it.issued_rack ELSE grt.rack END as grn_rack,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_package_mark WHEN it.marking_kept_at IS NOT NULL THEN it.issued_package_mark ELSE grt.package_mark END as grn_package_mark,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_grn_no ELSE gr.gr_no END as grn_item_gr_no,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_grn_date ELSE gr.date END as grn_item_gr_date,
                grt.trl_img_url as grn_item_image_url,
                COALESCE(it.kept_pricing_mode, gr.pricing_mode) as grn_item_pricing_mode, -- WH-183: the kept mode when set

                items.id as catalog_id,
                CASE WHEN it.details_kept_at IS NOT NULL THEN it.kept_item_name ELSE items.name END as catalog_name,
                -- WH-88 (migration 177): a cancelled line keeps the item's own word as it was at the cancel; lines kept before 177 keep the lot's word.
                CASE WHEN it.details_kept_at IS NOT NULL
                     THEN CASE WHEN it.kept_catalog_word_set THEN it.kept_catalog_packaging ELSE it.kept_packaging END
                     ELSE warehouse_security.line_catalog_packaging(grt.item_id) END as catalog_packaging,
                items.description as catalog_description,
                items.active as catalog_active

            FROM invoice_trl it
            LEFT JOIN dispatch_trl dt ON dt.id = it.disp_trl_id
            LEFT JOIN dispatch d ON d.id = dt.disp_id
            LEFT JOIN goodsreceived_trl grt ON grt.id = dt.gr_trl_id
            LEFT JOIN goodsreceived gr ON gr.id = grt.gr_id
            LEFT JOIN items ON items.id = grt.item_id
            WHERE it.invoice_id = p_invoice_id
            ORDER BY uuid_extract_timestamp(it.id), it.id
        LOOP
            v_invoice_items := v_invoice_items || jsonb_build_object(
                'item_id', v_item_record.item_id,
                'invoice_id', v_item_record.invoice_id,
                'disp_trl_id', v_item_record.disp_trl_id,
                'details_available', v_item_record.details_available,
                'duration', v_item_record.duration,
                'no_of_days', v_item_record.no_of_days,
                'charge', v_item_record.charge,
                'tax', v_item_record.tax,
                'labour_rate', v_item_record.labour_rate,
                -- Migration 164: the line's storage under the invoice's rule (null when the line has no quantity left to read).
                'storage_amount', CASE WHEN v_item_record.issued_storage_amount IS NOT NULL THEN v_item_record.issued_storage_amount
                                       WHEN v_item_record.dispatch_quantity IS NULL THEN NULL
                                       WHEN COALESCE(v_item_record.kept_pricing_mode, v_invoice_header.grn_pricing_mode) = 'ONE_TIME'
                                       THEN round(COALESCE(v_item_record.charge, 0) * v_item_record.dispatch_quantity, 2)
                                       ELSE warehouse_security.invoice_storage_amount(p_invoice_id, COALESCE(v_item_record.charge, 0),
                                            v_item_record.dispatch_quantity, COALESCE(v_item_record.duration, 1), v_item_record.no_of_days) END,

                'dispatch', jsonb_build_object(
                    'id', v_item_record.dispatch_item_id,
                    'gr_id', v_item_record.dispatch_gr_id,
                    'gr_trl_id', v_item_record.dispatch_gr_trl_id,
                    'disp_id', v_item_record.dispatch_disp_id,
                    -- WH-545 (migration 265): whether this caller may open the dispatch.
                    'can_open', warehouse_security.can_open_dispatch(v_item_record.dispatch_disp_id),
                    'quantity', v_item_record.dispatch_quantity,
                    'disp_no', v_item_record.dispatch_no,
                    'disp_date', v_item_record.dispatch_date
                ),

                'grn_item', jsonb_build_object(
                    'id', v_item_record.grn_item_id,
                    'gr_id', v_item_record.grn_item_gr_id,
                    'item_id', v_item_record.grn_item_item_id,
                    'name', v_item_record.grn_item_name,
                    'packaging', v_item_record.grn_item_packaging,
                    'original_quantity', v_item_record.grn_original_quantity,
                    'current_stock', v_item_record.grn_current_stock,
                    'weight', v_item_record.grn_weight,
                    'track_weight', COALESCE((SELECT itw.track_weight FROM public.items itw WHERE itw.id = v_item_record.grn_item_item_id), true),
                    'rack', v_item_record.grn_rack,
                    'package_mark', v_item_record.grn_package_mark,
                    'gr_no', v_item_record.grn_item_gr_no,
                    'gr_date', v_item_record.grn_item_gr_date,
                    'image_url', v_item_record.grn_item_image_url,
                    'pricing_mode', v_item_record.grn_item_pricing_mode
                ),

                'catalog', jsonb_build_object(
                    'id', v_item_record.catalog_id,
                    'name', v_item_record.catalog_name,
                    'packaging', v_item_record.catalog_packaging,
                    'description', v_item_record.catalog_description,
                    'active', v_item_record.catalog_active
                )
            );
        END LOOP;

        v_result := jsonb_build_object(
            'success', true,
            'data', jsonb_build_object(
                'header', jsonb_build_object(
                    'invoice_id', v_invoice_header.invoice_id,
                    'invoice_number', v_invoice_header.invoice_number,
                    'inv_prefix', v_invoice_header.inv_prefix,
                    'invoice_label', v_invoice_header.invoice_label,
                    'invoice_date', v_invoice_header.invoice_date,
                    'inv_fin_year', v_invoice_header.inv_fin_year,
                    'financial_year', v_invoice_header.financial_year,
                    'gr_id', v_invoice_header.gr_id,
                    'gr_no', v_invoice_header.gr_no,
                    'customer_id', v_invoice_header.customer_id,
                    'invoice_customer_name', v_invoice_header.invoice_customer_name,
                    'inv_name', v_invoice_header.inv_name,
                    'one_time_charge', v_invoice_header.one_time_charge,
                    'labour', v_invoice_header.labour,
                    'tax_amount', v_invoice_header.tax_amount,
                    'total', v_invoice_header.total,
                    'discount', v_invoice_header.discount,
                    'is_auto_generated', v_invoice_header.is_auto_generated,
                    'pricing_mode', v_invoice_header.pricing_mode,
                    'duration_mode', v_invoice_header.duration_mode,
                    -- Migration 164: the charging rule the invoice was made with.
                    'charging', jsonb_build_object('step_days', v_invoice_header.charge_step_days,
                                                   'minimum_days', v_invoice_header.charge_minimum_days,
                                                   'days_counted', v_invoice_header.duration_mode,
                                                   'rounding', v_invoice_header.total_rounding),
                    'notes', v_invoice_header.notes,
                    'created_by', v_invoice_header.created_by,
                    'updated_at', v_invoice_header.invoice_updated_at,
                    -- Migration 134: a cancelled invoice says so; who cancelled it is for administrators, supervisors and staff only.
                    'cancelled_at', v_invoice_header.cancelled_at,
                    'cancel_reason', v_invoice_header.cancel_reason,
                    'imported', v_invoice_header.imported,  -- Migration 191 (WH-180)
                    'cancelled_by', CASE WHEN auth.jwt()->>'role' = 'service_role' OR v_user_role IN ('admin', 'supervisor', 'staff') THEN v_invoice_header.cancelled_by END,
                    'cancelled_by_name', CASE WHEN auth.jwt()->>'role' = 'service_role' OR v_user_role IN ('admin', 'supervisor', 'staff') THEN v_invoice_header.cancelled_by_name END,

                    'customer', jsonb_build_object(
                        'id', v_invoice_header.customer_id,
                        'name', v_invoice_header.customer_name,
                        'first_name', v_invoice_header.customer_firstName,
                        'last_name', v_invoice_header.customer_lastName,
                        'address', v_invoice_header.customer_address,
                        'city', v_invoice_header.customer_city,
                        'mobile', v_invoice_header.customer_mobile,
                        'pincode', v_invoice_header.customer_pincode,
                        'state', v_invoice_header.customer_state,
                        'telephone1', v_invoice_header.customer_telephone1,
                        'telephone2', v_invoice_header.customer_telephone2,
                        'gst', v_invoice_header.customer_gst,
                        'email', v_invoice_header.customer_email,
                        'active', v_invoice_header.customer_active,
                        'contact', v_invoice_header.customer_contact,
                        'pan', v_invoice_header.customer_pan,
                        'auto_invoice_generation', v_invoice_header.customer_auto_invoice_generation,
                        'created_at', v_invoice_header.customer_created_at,
                        'updated_at', v_invoice_header.customer_updated_at
                    ),

                    'grn', jsonb_build_object(
                        'id', v_invoice_header.grn_id,
                        'gr_no', v_invoice_header.grn_number,
                        'registration', v_invoice_header.grn_registration,
                        'date', v_invoice_header.grn_date,
                        'sender_id', v_invoice_header.grn_sender_id,
                        'sender_name', v_invoice_header.grn_sender_name,
                        'customer_id', v_invoice_header.grn_customer_id,
                        'customer_name', v_invoice_header.grn_customer_name,
                        'supervisor_id', v_invoice_header.grn_supervisor_id,
                        'supervisor_name', v_invoice_header.grn_supervisor_name,
                        'note', v_invoice_header.grn_note,
                        'leon', v_invoice_header.grn_leon,
                        'out_of_stock', v_invoice_header.grn_out_of_stock,
                        'invoiced', v_invoice_header.grn_invoiced,
                        'image_url', v_invoice_header.gr_image_url,
                        'created_by', v_invoice_header.grn_created_by,
                        'updated_by', v_invoice_header.grn_updated_by,
                        'created_at', v_invoice_header.grn_created_at,
                        'updated_at', v_invoice_header.grn_updated_at,
                        'pricing_mode', v_invoice_header.grn_pricing_mode
                    ),

                    'created_by_info', jsonb_build_object(
                        'id', v_invoice_header.created_by,
                        'name', v_invoice_header.created_by_name,
                        'display_name', v_invoice_header.created_by_display_name,
                        'role', v_invoice_header.created_by_role
                    )
                -- Migration 172: paid_amount, due_amount and payment_status for administrators, supervisors and the invoice's customer.
                -- Migration 173: doc_type, linked_invoice and the gst object (warehouse_security.invoice_gst_json).
                ) || COALESCE(warehouse_security.invoice_gst_json(v_invoice_header.invoice_id), '{}'::jsonb)
                  || CASE WHEN auth.jwt()->>'role' = 'service_role' OR COALESCE(v_user_role, '') <> 'staff'
                          THEN warehouse_security.invoice_payment_state(v_invoice_header.invoice_id) ELSE '{}'::jsonb END,
                'items', v_invoice_items
            )
        );

        -- WH-306: a customer account is never answered a staff-only key (warehouse_security.customer_answer).
        RETURN warehouse_security.customer_answer(v_result);

    EXCEPTION
        WHEN OTHERS THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', 'Error retrieving invoice data: ' || SQLERRM
            );
    END;
    $function$;

REVOKE ALL ON FUNCTION public.get_invoice_data(uuid) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_invoice_data(uuid) TO service_role, authenticated;
