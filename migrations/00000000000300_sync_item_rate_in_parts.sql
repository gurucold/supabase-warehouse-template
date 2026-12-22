-- Migration 300 (topic "sync_item_rate_in_parts", WH-737): a changed item rate no longer makes the phones load their lots again, and a page
-- works out its rates at once. Faults H4, M5 and L1 of the backend review.
--
--  1. warehouse_security.grn_lot_rates(uuid[]): grn_lot_rate(lot, false) for a whole page of lots in one query. The rule stands in both
--     functions now: change them together.
--  2. warehouse_sync.expand: a changed item rate names only the lots whose rate it can still move: on no live invoice, and with no rate of
--     their own GRN that applies to them. When that ends, the change that ends it has a log row of its own.
--  3. public.get_sync_changes: one item rate never orders a reload of the lots. What the transaction changed besides goes first, then the lots
--     in parts, each within the page limit; a lot's part is fixed by its id, so a change between two answers lets no lot slip through. A rate
--     changed again later leaves its lots to its last change. A transaction too large for another reason is a reload, as before.
--  4. warehouse_sync.entity_rows: the rates of a page of lots and the photo marks of a page of GRNs are part of the page's own query.
--
-- The feed format stays 8. A position may now lie inside one transaction: 10^18 + xid * 1000 + the next part, still a string of digits the
-- phone keeps and sends back, so an older app works unchanged. Rows, columns and "v" are the same as before. get_sync_changes was last
-- written in full by migration 252; the text below is that one with the changes marked WH-737. No table, column, role or grant of an app
-- role changes; the new functions run for no app role.

DROP FUNCTION IF EXISTS pg_temp.patch_function(regprocedure, text[], text[]);
CREATE FUNCTION pg_temp.patch_function(p_function regprocedure, p_old text[], p_new text[]) RETURNS void
    LANGUAGE plpgsql AS $$
DECLARE
  v_def text := pg_get_functiondef(p_function);
  v_count integer;
  i integer;
BEGIN
  IF position('WH-737' IN v_def) > 0 THEN
    RETURN;  -- Already patched.
  END IF;
  IF array_length(p_old, 1) IS DISTINCT FROM array_length(p_new, 1) THEN
    RAISE EXCEPTION '%: the marker list and the replacement list differ in length', p_function;
  END IF;
  FOR i IN 1 .. array_length(p_old, 1) LOOP
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- 1. The rate of many lots at once: grn_lot_rate(lot, false) for every lot of the list, in one query.
-- ---------------------------------------------------------------------------------------------------------------------------------
CREATE FUNCTION warehouse_security.grn_lot_rates(p_lots uuid[])
 RETURNS TABLE(lot_id uuid, item_rate jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  WITH lot AS MATERIALIZED (
    SELECT t.id, t.gr_id, t.item_id, t.weight, warehouse_security.business_date(g.date) AS day, g.customer_id,
           CASE WHEN upper(COALESCE(g.pricing_mode, '')) = 'ONE_TIME' THEN 'one_time' ELSE 'monthly' END AS grn_type,
           CASE WHEN lower(COALESCE(g.pricing_mode, 'monthly')) IN ('one_time', 'one-time') THEN 'one_time' ELSE 'monthly' END AS item_type
      FROM public.goodsreceived_trl t LEFT JOIN public.goodsreceived g ON g.id = t.gr_id
     WHERE t.id = ANY (p_lots)),
  billed AS MATERIALIZED (
    SELECT dt.gr_trl_id AS lot_id, it.id, it.charge, it.labour_rate, it.tax, d.disp_date
      FROM lot
      JOIN public.dispatch_trl dt ON dt.gr_trl_id = lot.id
      JOIN public.dispatch d ON d.id = dt.disp_id
      JOIN public.invoice_trl it ON it.disp_trl_id = dt.id
      JOIN public.invoice inv ON inv.id = it.invoice_id
     WHERE inv.deleted_at IS NULL AND inv.cancelled_at IS NULL AND COALESCE(inv.notes, '') NOT LIKE '%[CANCELLED:%'),
  -- The first line of the lot by dispatch date, then id; "varies" when the lot's lines do not all carry the same figures.
  invoiced AS (
    SELECT DISTINCT ON (b.lot_id) b.lot_id, b.charge, b.labour_rate, b.tax, v.varies
      FROM billed b
      JOIN (SELECT x.lot_id, count(DISTINCT (x.charge, x.labour_rate, x.tax)) > 1 AS varies FROM billed x GROUP BY x.lot_id) v ON v.lot_id = b.lot_id
     ORDER BY b.lot_id, b.disp_date, b.id)
  SELECT lot.id, jsonb_build_object(
      'source', CASE WHEN i.lot_id IS NOT NULL THEN 'invoice' WHEN r.weight_min IS NOT NULL THEN 'grn'
                     WHEN p.id IS NOT NULL THEN CASE WHEN p.customer_id IS NOT NULL THEN 'customer' ELSE 'item' END END,
      'unit_price', CASE WHEN i.lot_id IS NOT NULL THEN i.charge WHEN r.weight_min IS NOT NULL THEN r.unit_price ELSE p.unit_price END,
      'labour_rate', CASE WHEN i.lot_id IS NOT NULL THEN i.labour_rate WHEN r.weight_min IS NOT NULL THEN r.labour_rate ELSE p.labour_rate END,
      'tax_percent', CASE WHEN i.lot_id IS NOT NULL THEN i.tax::numeric(5,2) WHEN r.weight_min IS NOT NULL THEN r.tax_percent ELSE p.tax_percent END,
      'weight_min', COALESCE(r.weight_min, p.weight_min),
      'weight_max', COALESCE(r.weight_max, p.weight_max),
      'varies', COALESCE(i.varies, false))
    FROM lot
    LEFT JOIN invoiced i ON i.lot_id = lot.id
    -- The GRN's own rate.
    LEFT JOIN LATERAL (
      SELECT g.unit_price, g.labour_rate, g.tax_percent, g.weight_min, g.weight_max
        FROM public.grn_rates g
       WHERE i.lot_id IS NULL AND g.gr_id = lot.gr_id AND g.item_id = lot.item_id AND g.price_type = lot.grn_type
         AND COALESCE(lot.weight, 0) BETWEEN g.weight_min AND g.weight_max
       ORDER BY (g.weight_max - g.weight_min), g.weight_min
       LIMIT 1) r ON true
    -- The customer's rate, else the item's default rate (find_storage_price; the customer's rows sort first, so its "no default while
    -- the customer has a rate" needs no test of its own).
    LEFT JOIN LATERAL (
      SELECT isp.id, isp.customer_id, isp.unit_price, isp.labour_rate, isp.tax_percent, isp.weight_min, isp.weight_max
        FROM public.item_storage_prices isp
       WHERE i.lot_id IS NULL AND r.weight_min IS NULL
         AND isp.item_id = lot.item_id AND isp.price_type = lot.item_type
         AND (isp.customer_id IS NULL OR isp.customer_id = lot.customer_id)
         AND lot.weight BETWEEN isp.weight_min AND isp.weight_max
         AND ((isp.effective_from <= lot.day AND (isp.effective_to IS NULL OR lot.day <= isp.effective_to))
              OR (isp.customer_id IS NULL AND lot.day < isp.effective_from
                  AND isp.effective_from = (SELECT min(f.effective_from) FROM public.item_storage_prices f
                                             WHERE f.item_id = isp.item_id AND f.price_type = isp.price_type AND f.customer_id IS NULL)))
       ORDER BY (isp.customer_id IS NULL), (isp.weight_max - isp.weight_min), isp.effective_from DESC, isp.id
       LIMIT 1) p ON true
$function$;
REVOKE ALL ON FUNCTION warehouse_security.grn_lot_rates(uuid[]) FROM PUBLIC, anon, authenticated, service_role;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- 2. A position inside one transaction: 10^18 + xid * 1000 + the next part. A plain xid is below 10^15.
-- ---------------------------------------------------------------------------------------------------------------------------------
CREATE FUNCTION warehouse_sync.position_xid(p_position text)
 RETURNS xid8 LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog'
AS $function$ SELECT CASE WHEN p_position::numeric >= 1000000000000000000 THEN div(p_position::numeric - 1000000000000000000, 1000)::text::xid8 ELSE p_position::xid8 END $function$;
CREATE FUNCTION warehouse_sync.position_part(p_position text)
 RETURNS integer LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog'
AS $function$ SELECT CASE WHEN p_position::numeric >= 1000000000000000000 THEN mod(p_position::numeric, 1000)::integer END $function$;
CREATE FUNCTION warehouse_sync.part_position(p_xid xid8, p_part integer)
 RETURNS text LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog'
AS $function$ SELECT (1000000000000000000 + p_xid::text::numeric * 1000 + p_part)::text $function$;
CREATE FUNCTION warehouse_sync.lot_part(p_id text)
 RETURNS integer LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog'
AS $function$ SELECT (hashtext(p_id) & 2147483647) % 1000 $function$;
CREATE FUNCTION warehouse_sync.is_item_rate_fact(r warehouse_sync.change_log)
 RETURNS boolean LANGUAGE sql IMMUTABLE SET search_path TO 'pg_catalog'
AS $function$ SELECT r.tbl = 'lot_rate' AND starts_with(r.row_key, 'item:') $function$;
-- The item rate facts of the list that are the last of their rate: a rate changed again before p_safe (or the item's rate for every
-- customer changed later) leaves its lots to that later change.
CREATE FUNCTION warehouse_sync.last_item_rates(p_facts warehouse_sync.change_log[], p_safe xid8)
 RETURNS warehouse_sync.change_log[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  WITH later AS MATERIALIZED (
    SELECT l.row_key, max(l.xid) AS xid FROM warehouse_sync.change_log l
     WHERE l.tbl = 'lot_rate' AND l.xid > (SELECT min(f.xid) FROM unnest(p_facts) f) AND l.xid < p_safe AND starts_with(l.row_key, 'item:')
     GROUP BY l.row_key)
  SELECT ARRAY(SELECT f FROM unnest(p_facts) f
                WHERE NOT EXISTS (SELECT 1 FROM later WHERE later.xid > f.xid AND later.row_key IN (f.row_key, 'item:' || split_part(f.row_key, ':', 2))))
$function$;
-- The lots of these item rate facts from part p_part on, whole parts while they fit in p_room (p_first: at least one part), and the next part (NULL: none left).
CREATE FUNCTION warehouse_sync.rate_lots(p_role text, p_facts warehouse_sync.change_log[], p_part integer, p_room integer, p_first boolean, OUT keys text[], OUT next_part integer)
 LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
  WITH lots AS MATERIALIZED (
         SELECT k.id, k.part FROM (SELECT DISTINCT x.id, warehouse_sync.lot_part(x.id) AS part FROM warehouse_sync.expand(p_role, p_facts) x WHERE x.e = 'goodsreceived_trl') k
          WHERE k.part >= p_part),
       parts AS (SELECT l.part, sum(count(*)) OVER (ORDER BY l.part) AS total FROM lots l GROUP BY l.part),
       upto AS (SELECT COALESCE(max(p.part) FILTER (WHERE p.total <= p_room), CASE WHEN p_first THEN min(p.part) END, -1) AS part FROM parts p)
  SELECT ARRAY(SELECT 'goodsreceived_trl' || chr(31) || l.id FROM lots l WHERE l.part <= upto.part),
         (SELECT min(l.part) FROM lots l WHERE l.part > upto.part)
    FROM upto
$function$;
REVOKE ALL ON FUNCTION warehouse_sync.position_xid(text), warehouse_sync.position_part(text), warehouse_sync.part_position(xid8, integer),
  warehouse_sync.lot_part(text), warehouse_sync.is_item_rate_fact(warehouse_sync.change_log), warehouse_sync.last_item_rates(warehouse_sync.change_log[], xid8),
  warehouse_sync.rate_lots(text, warehouse_sync.change_log[], integer, integer, boolean) FROM PUBLIC, anon, authenticated, service_role;

SELECT pg_temp.patch_function('warehouse_sync.check_copy(text,text,text)', ARRAY['v_pos := p_position::xid8;'], ARRAY['v_pos := warehouse_sync.position_xid(p_position);']);
SELECT pg_temp.patch_function('public.get_sync_checksums(text,text,text[])', ARRAY['p_position::xid8'], ARRAY['warehouse_sync.position_xid(p_position)']);

-- ---------------------------------------------------------------------------------------------------------------------------------
-- 3. expand: a changed item rate names only the lots whose rate it can still move.
-- ---------------------------------------------------------------------------------------------------------------------------------
SELECT pg_temp.patch_function('warehouse_sync.expand(text,warehouse_sync.change_log[])', ARRAY[
$a$    UNION ALL SELECT lr.xid, 'goodsreceived_trl', t.id::text FROM lr JOIN public.goodsreceived_trl t ON t.item_id = lr.a
      WHERE lr.kind = 'item' AND p_role <> 'customer'
        AND (lr.b IS NULL OR EXISTS (SELECT 1 FROM public.goodsreceived g WHERE g.id = t.gr_id AND g.customer_id = lr.b))$a$], ARRAY[
$b$    -- WH-737: the lots grn_lot_rate prices by the item or the customer. A lot on a live invoice or with a rate of its own GRN keeps
    -- that figure; when that ends (or the lot's item, weight, GRN customer or pricing mode changes), the change has a log row of its own.
    UNION ALL SELECT lr.xid, 'goodsreceived_trl', t.id::text FROM lr
      JOIN public.goodsreceived_trl t ON t.item_id = lr.a
      JOIN public.goodsreceived g ON g.id = t.gr_id AND (lr.b IS NULL OR g.customer_id = lr.b)
      WHERE lr.kind = 'item' AND p_role <> 'customer'
        AND NOT EXISTS (SELECT 1 FROM public.dispatch_trl dt JOIN public.invoice_trl it ON it.disp_trl_id = dt.id JOIN public.invoice inv ON inv.id = it.invoice_id
                         WHERE dt.gr_trl_id = t.id AND inv.deleted_at IS NULL AND inv.cancelled_at IS NULL AND COALESCE(inv.notes, '') NOT LIKE '%[CANCELLED:%')
        AND NOT EXISTS (SELECT 1 FROM public.grn_rates r WHERE r.gr_id = t.gr_id AND r.item_id = t.item_id
                           AND r.price_type = CASE WHEN upper(COALESCE(g.pricing_mode, '')) = 'ONE_TIME' THEN 'one_time' ELSE 'monthly' END
                           AND COALESCE(t.weight, 0) BETWEEN r.weight_min AND r.weight_max)$b$]);

-- ---------------------------------------------------------------------------------------------------------------------------------
-- 4. entity_rows: the rates and the photo marks of a page in the page's own query.
-- ---------------------------------------------------------------------------------------------------------------------------------
SELECT pg_temp.patch_function('warehouse_sync.entity_rows(text,uuid,uuid[],text,text[],text,integer)', ARRAY[
$a$  v_limit text := COALESCE(p_limit::text, 'ALL');$a$,
$a$    v_cols := v_cols || ', warehouse_security.grn_lot_rate(t.id, false) AS item_rate';$a$,
$a$  RETURN QUERY EXECUTE format($a$,
$a$' || warehouse_sync.grn_photos_missing_part(t.id)'$a$], ARRAY[
$b$  v_limit text := COALESCE(p_limit::text, 'ALL'); v_rates boolean := false;$b$,
$b$    v_cols := v_cols || ', r.item_rate';
    v_rates := true;$b$,
$b$  IF v_rates THEN
    -- The page's lots first, then their rates in one call (WH-737).
    RETURN QUERY EXECUTE format(
      'WITH page AS MATERIALIZED (SELECT t.* FROM %s t WHERE (%s)%s%s ORDER BY t.id LIMIT %s)'
      || ' SELECT t.id::text, to_jsonb(x) FROM page t LEFT JOIN warehouse_security.grn_lot_rates(ARRAY(SELECT p.id FROM page p)) r ON r.lot_id = t.id'
      || ' CROSS JOIN LATERAL (SELECT %s) x ORDER BY t.id',
      v_tbl, v_where,
      CASE WHEN p_ids IS NOT NULL THEN ' AND t.id = ANY ($3::uuid[])' ELSE '' END,
      CASE WHEN p_after IS NOT NULL THEN ' AND t.id > $4::uuid' ELSE '' END,
      v_limit, v_cols)
      USING p_profile, p_customers, p_ids, p_after;
    RETURN;
  END IF;
  RETURN QUERY EXECUTE format($b$,
$b$' || COALESCE((SELECT jsonb_build_object(''photos_missing'', count(*)::integer) FROM public.grn_missing_photos m WHERE m.grn_id = t.id HAVING count(*) > 0), ''{}''::jsonb)'$b$]);

-- ---------------------------------------------------------------------------------------------------------------------------------
-- 5. get_sync_changes: an item rate never orders a reload of the lots; a rate changed again waits for its last change.
-- ---------------------------------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.get_sync_changes(p_position text, p_copy text, p_limit integer DEFAULT 2000, p_after_reload boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'public', 'pg_temp'
 SET "TimeZone" TO 'UTC'
AS $function$
DECLARE
  c record; v_check jsonb; v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 2000);
  v_pos xid8; v_safe xid8 := pg_snapshot_xmin(pg_current_snapshot());
  v_rows warehouse_sync.change_log[]; v_cand warehouse_sync.change_log[]; v_last xid8; v_trunc boolean;
  v_take xid8[]; v_with_keys integer; v_first xid8; v_keys text[]; v_reload text[] := '{}'; v_end xid8; v_more boolean;
  v_grn_entities text[] := ARRAY['goodsreceived', 'goodsreceived_trl', 'grn_images', 'grn_rates', 'grn_lock', 'grn_replacements'];
  v_grns uuid[]; v_ahead warehouse_sync.change_log[]; v_extra text[];
  -- WH-737: the lots of one transaction's item rates, sent in parts when a page cannot hold them.
  v_part integer; v_rate warehouse_sync.change_log[]; v_rest text[]; v_next_part integer; v_partial text;
BEGIN
  PERFORM warehouse_security.authorize_rpc('get_sync_changes',
    jsonb_build_object('p_position', p_position, 'p_copy', p_copy, 'p_limit', p_limit, 'p_after_reload', p_after_reload));
  c := warehouse_sync.caller();
  v_check := warehouse_sync.check_copy(c.access, p_position, p_copy);
  IF v_check ? 'success' THEN RETURN v_check; END IF;
  IF v_check IS NOT NULL THEN
    RETURN jsonb_build_object('success', true, 'format', (SELECT s.format FROM warehouse_sync.state s), 'position', p_position,
      'as_of', warehouse_sync.as_of(v_safe), 'more', false, 'reload_all', v_check->'reload_all', 'reload', '[]'::jsonb, 'changes', '[]'::jsonb);
  END IF;
  v_pos := warehouse_sync.position_xid(p_position);
  v_part := warehouse_sync.position_part(p_position);

  -- WH-737: a position inside a transaction: the lots of its item rates from that part on; everything else of it is delivered.
  IF v_part IS NOT NULL THEN
    v_first := v_pos;
    v_pos := warehouse_sync.next_xid(v_pos);
    v_rate := ARRAY(SELECT l FROM warehouse_sync.change_log l WHERE l.xid = v_first AND warehouse_sync.is_item_rate_fact(l));
    SELECT x.keys, x.next_part INTO v_keys, v_next_part
      FROM warehouse_sync.rate_lots(c.role, warehouse_sync.last_item_rates(v_rate, v_safe), v_part, v_limit, true) x;
    IF cardinality(v_keys) = 0 THEN
      v_part := NULL; v_keys := NULL;
    END IF;
  END IF;

  -- The caller's log rows from the position, below the safe id (every transaction under it has ended), one more than a page:
  -- whole transactions are taken and the last one read may be cut, so it waits for the next call.
  v_rows := ARRAY(SELECT l FROM warehouse_sync.caller_log(c.role, c.customers, v_pos, v_safe, v_limit + 1) l);
  v_trunc := cardinality(v_rows) > v_limit;
  IF v_trunc THEN
    v_last := (SELECT max(r.xid) FROM unnest(v_rows) r);
    v_cand := ARRAY(SELECT r FROM unnest(v_rows) r WHERE r.xid < v_last);
  ELSE
    v_cand := v_rows;
  END IF;

  IF v_part IS NOT NULL THEN
    v_take := ARRAY[v_first];
    v_cand := '{}';
    v_end := v_pos;
    v_partial := CASE WHEN v_next_part IS NOT NULL THEN warehouse_sync.part_position(v_first, v_next_part) END;
    v_more := true;
  ELSIF v_trunc AND cardinality(v_cand) = 0 THEN
    -- One transaction alone holds more rows than a page: the caller reloads the entities it touched (never a split page). WH-737: the lots
    -- whose rate it moved by the item are not reloaded; they follow in parts.
    v_reload := ARRAY(SELECT DISTINCT a FROM (SELECT DISTINCT r.tbl, warehouse_sync.is_item_rate_fact(r) AS by_item
                        FROM warehouse_sync.caller_log(c.role, c.customers, v_last, warehouse_sync.next_xid(v_last), NULL) r) t, unnest(warehouse_sync.affected(t.tbl)) a
                      WHERE a = ANY (warehouse_sync.entities(c.role)) AND NOT (a = 'goodsreceived_trl' AND (t.by_item OR t.tbl = 'item_storage_prices')) ORDER BY a);
    v_partial := CASE WHEN c.role <> 'customer' AND NOT 'goodsreceived_trl' = ANY (v_reload) AND EXISTS (SELECT 1 FROM warehouse_sync.change_log l WHERE l.xid = v_last AND warehouse_sync.is_item_rate_fact(l))
                      THEN warehouse_sync.part_position(v_last, 0) END;
    v_end := warehouse_sync.next_xid(v_last);
    v_more := true;
  ELSE
    -- WH-737: a rate that changed again later leaves its lots to that later change.
    v_rate := ARRAY(SELECT r FROM unnest(v_cand) r WHERE warehouse_sync.is_item_rate_fact(r));
    IF cardinality(v_rate) > 0 THEN
      v_rate := warehouse_sync.last_item_rates(v_rate, v_safe);
      v_cand := ARRAY(SELECT r FROM unnest(v_cand) r WHERE NOT warehouse_sync.is_item_rate_fact(r)) || v_rate;
    END IF;
    -- Entries per transaction after the server's additions; whole transactions in id order while the page stays within the limit.
    WITH per AS (SELECT k.xid, count(*) AS n FROM warehouse_sync.expand(c.role, v_cand) k GROUP BY k.xid),
         cum AS (SELECT per.xid, sum(per.n) OVER (ORDER BY per.xid) AS s FROM per)
    SELECT (SELECT count(*) FROM per), (SELECT min(per.xid) FROM per),
           ARRAY(SELECT cum.xid FROM cum WHERE cum.s <= v_limit ORDER BY cum.xid)
      INTO v_with_keys, v_first, v_take;
    IF v_with_keys > 0 AND cardinality(v_take) = 0 THEN
      -- The first transaction alone gives more entries than a page. WH-737: the lots its item rates bring are sent in parts (a lot's part is
      -- fixed by its id), after what else the transaction changed; only when that alone is more than a page is it reloaded.
      v_rate := ARRAY(SELECT r FROM unnest(v_rate) r WHERE r.xid = v_first);
      v_rest := ARRAY(SELECT DISTINCT k.e || chr(31) || k.id FROM warehouse_sync.expand(c.role,
                        ARRAY(SELECT r FROM unnest(v_cand) r WHERE r.xid = v_first AND NOT warehouse_sync.is_item_rate_fact(r))) k);
      IF cardinality(v_rest) > v_limit THEN
        v_reload := ARRAY(SELECT DISTINCT split_part(k, chr(31), 1) AS e FROM unnest(v_rest) k WHERE split_part(k, chr(31), 1) <> 'money' ORDER BY e);
        v_next_part := CASE WHEN cardinality(v_rate) > 0 AND NOT 'goodsreceived_trl' = ANY (v_reload) THEN 0 END;
      ELSE
        SELECT ARRAY(SELECT DISTINCT u FROM unnest(v_rest || x.keys) u), x.next_part INTO v_keys, v_next_part
          FROM warehouse_sync.rate_lots(c.role, v_rate, 0, v_limit - cardinality(v_rest), cardinality(v_rest) = 0) x;
        v_take := ARRAY[v_first];
      END IF;
      v_partial := CASE WHEN v_next_part IS NOT NULL THEN warehouse_sync.part_position(v_first, v_next_part) END;
      v_end := warehouse_sync.next_xid(v_first);
      v_more := true;
    ELSE
      SELECT array_agg(k.e || chr(31) || k.id) INTO v_keys
        FROM (SELECT DISTINCT x.e, x.id FROM warehouse_sync.expand(c.role, ARRAY(SELECT r FROM unnest(v_cand) r WHERE r.xid = ANY (v_take))) x) k;
      IF cardinality(v_take) = v_with_keys THEN
        IF v_trunc THEN v_end := v_last; v_more := true; ELSE v_end := GREATEST(v_pos, v_safe); v_more := false; END IF;
      ELSE
        v_end := warehouse_sync.next_xid((SELECT max(x) FROM unnest(v_take) x));
        v_more := true;
      END IF;
    END IF;
  END IF;

  -- WH-418: Atomic GRN delivery across overlapping server saves.
  -- Path 2 (post-reload): close over all committed GRN-family changes visible at xid >= v_end without advancing v_end.
  -- Path 1 (normal catch-up / paginated split): close over GRNs touched in this page without advancing v_end or leaking money marks.
  IF COALESCE(p_after_reload, false) AND NOT v_more AND cardinality(v_reload) = 0 THEN
    v_ahead := ARRAY(SELECT l FROM warehouse_sync.ahead_grn_log(c.role, c.customers, v_end, NULL) l);
  ELSIF v_keys IS NOT NULL AND cardinality(v_reload) = 0 THEN
    SELECT ARRAY(
      SELECT DISTINCT g FROM (
        SELECT r.grn_id AS g FROM unnest(v_cand) r
          WHERE r.xid = ANY (v_take) AND r.grn_id IS NOT NULL
        UNION ALL
        SELECT split_part(k, chr(31), 2)::uuid AS g FROM unnest(v_keys) k
          WHERE split_part(k, chr(31), 1) = 'goodsreceived'
        UNION ALL
        SELECT t.gr_id AS g FROM unnest(v_keys) k
          JOIN public.goodsreceived_trl t ON t.id = split_part(k, chr(31), 2)::uuid
          WHERE split_part(k, chr(31), 1) = 'goodsreceived_trl'
      ) q WHERE g IS NOT NULL
    ) INTO v_grns;
    IF cardinality(v_grns) > 0 THEN
      v_ahead := ARRAY(SELECT l FROM warehouse_sync.ahead_grn_log(c.role, c.customers, v_end, v_grns) l);
    END IF;
  END IF;

  IF cardinality(v_ahead) > 0 THEN
    SELECT array_agg(k.e || chr(31) || k.id) INTO v_extra
      FROM (
        SELECT DISTINCT x.e, x.id
        FROM warehouse_sync.expand(c.role, v_ahead) x
        WHERE x.e = ANY (v_grn_entities)
      ) k;
    IF v_extra IS NOT NULL THEN
      SELECT array_agg(DISTINCT u) INTO v_keys
        FROM unnest(COALESCE(v_keys, '{}'::text[]) || v_extra) u;
    END IF;
  END IF;

  -- A reload the log orders itself (tbl 'reload'), for the positions this answer passes.
  IF 'grn_lock' = ANY (warehouse_sync.entities(c.role)) AND NOT 'grn_lock' = ANY (v_reload) AND EXISTS (
      SELECT 1 FROM warehouse_sync.change_log l
      WHERE l.tbl = 'reload' AND l.row_key = 'grn_lock' AND l.xid >= v_pos AND l.xid < v_end) THEN
    v_reload := v_reload || 'grn_lock'::text;
  END IF;

  RETURN jsonb_build_object('success', true, 'format', (SELECT s.format FROM warehouse_sync.state s), 'position', COALESCE(v_partial, v_end::text),
    'as_of', warehouse_sync.as_of(v_safe), 'more', v_more, 'reload_all', NULL, 'reload', to_jsonb(v_reload),
    'changes', CASE WHEN v_keys IS NULL THEN '[]'::jsonb ELSE warehouse_sync.entries(c.role, c.profile, c.customers, v_keys) END);
END $function$;

ALTER FUNCTION warehouse_security.grn_lot_rates(uuid[]) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.position_xid(text) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.position_part(text) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.part_position(xid8, integer) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.lot_part(text) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.is_item_rate_fact(warehouse_sync.change_log) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.last_item_rates(warehouse_sync.change_log[], xid8) OWNER TO supabase_admin;
ALTER FUNCTION warehouse_sync.rate_lots(text, warehouse_sync.change_log[], integer, integer, boolean) OWNER TO supabase_admin;

COMMENT ON FUNCTION warehouse_security.grn_lot_rates(uuid[]) IS
  'WH-737: grn_lot_rate(lot, false) for many lots in one query (the sync feed). The rule is the same as in grn_lot_rate and find_storage_price: change them together.';
COMMENT ON FUNCTION warehouse_security.grn_lot_rate(uuid, boolean) IS
  'WH-348: the rate one lot is charged at. warehouse_security.grn_lot_rates holds the same rule for many lots: change them together.';

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);
