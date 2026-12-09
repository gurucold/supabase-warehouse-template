-- get_grn_prefixes_with_stock (WH-580): each prefix also carries stock_quantity, the sum of goodsreceived_trl.stock over the same rows the count uses
-- (stock > 0, same filters, same prefix rule), so the Dispatch "Choose goods" pad can rank a customer's series by quantity.
-- Same arguments, same access (same authorize_rpc line); prefix and grn_count are unchanged. stock_quantity is a JSON number.
CREATE OR REPLACE FUNCTION public.get_grn_prefixes_with_stock(p_customer_id uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'public', 'extensions', 'utils', 'pg_temp'
    AS $$
DECLARE
    v_result jsonb;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_grn_prefixes_with_stock',jsonb_build_object('p_customer_id',p_customer_id));
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object('prefix', prefix, 'grn_count', grn_count, 'stock_quantity', stock_quantity)
        ),
        '[]'::jsonb
    ) INTO v_result
    FROM (
        SELECT p.prefix, COUNT(DISTINCT p.id)::integer as grn_count, SUM(p.stock) AS stock_quantity
        FROM (
            SELECT gr.id, gt.stock,
                   COALESCE(NULLIF(upper(btrim(substring(gr.gr_no from '^[^0-9]*'))), ''), left(btrim(gr.gr_no), 1)) AS prefix
            FROM goodsreceived gr
            JOIN goodsreceived_trl gt ON gr.id = gt.gr_id
            WHERE gr.deleted_at IS NULL
              AND gt.stock > 0
              AND (p_customer_id IS NULL OR gr.customer_id = p_customer_id)
              AND btrim(COALESCE(gr.gr_no, '')) <> ''
        ) p
        GROUP BY p.prefix
        ORDER BY p.prefix
    ) sub;

    RETURN utils.success_response(v_result);
EXCEPTION
    WHEN OTHERS THEN
        RETURN utils.database_error_response('Failed to get GRN prefixes', SQLERRM, SQLSTATE);
END;
$$;
