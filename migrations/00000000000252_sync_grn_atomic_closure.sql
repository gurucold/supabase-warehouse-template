-- WH-418: Atomic GRN delivery across overlapping server saves (contract product/tech/sync-grn-atomic-closure.md).
--  1. Complete grn_id tagging in warehouse_sync.log_change() for grn_images, grn_rates, grn_replacements, and lot_rate ('grn:'/'lot:'),
--     plus backfill of existing grn_images/grn_rates/grn_replacements log rows and partial index change_log_grn_xid.
--  2. Narrow warehouse_sync.expand() grn_lock fan-out to tbl IN ('goodsreceived', 'goodsreceived_trl', 'grn_lock') so the new grn_id tags
--     on grn_images, grn_rates, grn_replacements, and lot_rate do not emit spurious grn_lock entries.
--  3. New internal helper warehouse_sync.ahead_grn_log(p_role, p_customers, p_from, p_grns) reading committed GRN-family rows >= p_from
--     visible in the caller's MVCC snapshot with exact caller_log role/customer visibility filters.
--  4. Replace public.get_sync_changes(text, text, integer) with (text, text, integer DEFAULT 2000, boolean DEFAULT false):
--     - Path 1 (always active when v_keys IS NOT NULL and no full-txn v_reload replaced the page): forward closure of touched GRNs
--       across committed transactions at xid >= v_end, filtered to GRN-family entities only, without changing v_end, v_more, or as_of.
--     - Path 2 (when p_after_reload is true, NOT v_more, and cardinality(v_reload) = 0): forward closure of all committed GRN-family
--       changes visible at xid >= v_end without advancing v_end past v_safe.
--  5. Feed format stays 8 (no forced reloads).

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
    v_count := (length(v_def) - length(replace(v_def, p_old[i], ''))) / length(p_old[i]);
    IF v_count <> 1 THEN
      RAISE EXCEPTION '%: expected marker % once, found % times', p_function, i, v_count;
    END IF;
    v_def := replace(v_def, p_old[i], p_new[i]);
  END LOOP;
  EXECUTE v_def;
END $$;

-- ===== 1. Complete grn_id tagging on warehouse_sync.log_change() =====
SELECT pg_temp.patch_function('warehouse_sync.log_change()'::regprocedure, ARRAY[
$m$    PERFORM warehouse_sync.log_entry(t, r->>'id', op, oc, nc, CASE WHEN t = 'goodsreceived_trl' THEN COALESCE(ng, og) END, NULL);$m$,
$m$  WHEN 'grn_replacements' THEN
    PERFORM warehouse_sync.log_entry(t, r->>'id', op, NULL, NULL, NULL, NULL);
    g := (r->>'grn_id')::uuid;$m$,
$m$    PERFORM warehouse_sync.log_entry('grn_rates', r->>'id', op, oc, nc, NULL, NULL);$m$,
$m$    PERFORM warehouse_sync.log_entry('lot_rate', lk, 'U', NULL, NULL, NULL, NULL);$m$
], ARRAY[
$m$    PERFORM warehouse_sync.log_entry(t, r->>'id', op, oc, nc, COALESCE(ng, og), NULL);$m$,
$m$  WHEN 'grn_replacements' THEN
    g := (r->>'grn_id')::uuid;
    PERFORM warehouse_sync.log_entry(t, r->>'id', op, NULL, NULL, g, NULL);$m$,
$m$    PERFORM warehouse_sync.log_entry('grn_rates', r->>'id', op, oc, nc, COALESCE((n->>'gr_id')::uuid, (o->>'gr_id')::uuid), NULL);$m$,
$m$    g := CASE split_part(lk, ':', 1)
      WHEN 'grn' THEN split_part(lk, ':', 2)::uuid
      WHEN 'lot' THEN (SELECT tr.gr_id FROM public.goodsreceived_trl tr WHERE tr.id = split_part(lk, ':', 2)::uuid)
      ELSE NULL END;
    PERFORM warehouse_sync.log_entry('lot_rate', lk, 'U', NULL, NULL, g, NULL);$m$
]);

-- Backfill grn_id on existing change_log rows for grn_images, grn_rates, and grn_replacements.
UPDATE warehouse_sync.change_log cl
SET grn_id = gi.grn_id
FROM public.grn_images gi
WHERE cl.tbl = 'grn_images' AND cl.grn_id IS NULL AND cl.row_key = gi.id::text;

UPDATE warehouse_sync.change_log cl
SET grn_id = gr.gr_id
FROM public.grn_rates gr
WHERE cl.tbl = 'grn_rates' AND cl.grn_id IS NULL AND cl.row_key = gr.id::text;

UPDATE warehouse_sync.change_log cl
SET grn_id = gp.grn_id
FROM warehouse_security.grn_replacements gp
WHERE cl.tbl = 'grn_replacements' AND cl.grn_id IS NULL AND cl.row_key = gp.id::text;

CREATE INDEX IF NOT EXISTS change_log_grn_xid
  ON warehouse_sync.change_log (grn_id, xid)
  WHERE grn_id IS NOT NULL;

-- ===== 2. Narrow grn_lock fan-out in warehouse_sync.expand() =====
SELECT pg_temp.patch_function('warehouse_sync.expand(text, warehouse_sync.change_log[])'::regprocedure, ARRAY[
$m$    UNION ALL SELECT l.xid, 'grn_lock', l.grn_id::text FROM l WHERE l.grn_id IS NOT NULL$m$
], ARRAY[
$m$    UNION ALL SELECT l.xid, 'grn_lock', l.grn_id::text FROM l WHERE l.grn_id IS NOT NULL AND l.tbl IN ('goodsreceived', 'goodsreceived_trl', 'grn_lock')$m$
]);

-- ===== 3. Internal helper warehouse_sync.ahead_grn_log() =====
CREATE FUNCTION warehouse_sync.ahead_grn_log(
  p_role text,
  p_customers uuid[],
  p_from xid8,
  p_grns uuid[]
) RETURNS SETOF warehouse_sync.change_log
 LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
  IF p_grns IS NOT NULL AND cardinality(p_grns) = 0 THEN
    RETURN;
  END IF;

  IF p_role IN ('admin', 'supervisor', 'staff') THEN
    IF p_grns IS NOT NULL THEN
      RETURN QUERY SELECT * FROM warehouse_sync.change_log l
        WHERE l.grn_id IS NOT NULL
          AND l.grn_id = ANY (p_grns)
          AND l.xid >= p_from
          AND l.tbl <> ALL (ARRAY['dispatch', 'dispatch_trl', 'dispatch_images', 'invoice', 'invoice_trl', 'payments', 'orders', 'order_items'])
          AND (p_role <> 'staff' OR NOT l.tbl = ANY (warehouse_sync.staff_hidden_log_tables()))
        ORDER BY l.xid;
    ELSE
      RETURN QUERY SELECT * FROM warehouse_sync.change_log l
        WHERE l.grn_id IS NOT NULL
          AND l.xid >= p_from
          AND l.tbl <> ALL (ARRAY['dispatch', 'dispatch_trl', 'dispatch_images', 'invoice', 'invoice_trl', 'payments', 'orders', 'order_items'])
          AND (p_role <> 'staff' OR NOT l.tbl = ANY (warehouse_sync.staff_hidden_log_tables()))
        ORDER BY l.xid;
    END IF;
  ELSIF p_role = 'customer' THEN
    IF p_grns IS NOT NULL THEN
      RETURN QUERY SELECT * FROM warehouse_sync.change_log l
        WHERE l.grn_id IS NOT NULL
          AND l.grn_id = ANY (p_grns)
          AND l.xid >= p_from
          AND l.tbl = ANY (warehouse_sync.customer_log_tables())
          AND (l.old_customer = ANY (p_customers) OR l.new_customer = ANY (p_customers))
        ORDER BY l.xid;
    ELSE
      RETURN QUERY SELECT * FROM warehouse_sync.change_log l
        WHERE l.grn_id IS NOT NULL
          AND l.xid >= p_from
          AND l.tbl = ANY (warehouse_sync.customer_log_tables())
          AND (l.old_customer = ANY (p_customers) OR l.new_customer = ANY (p_customers))
        ORDER BY l.xid;
    END IF;
  END IF;
END $$;
ALTER FUNCTION warehouse_sync.ahead_grn_log(text, uuid[], xid8, uuid[]) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION warehouse_sync.ahead_grn_log(text, uuid[], xid8, uuid[]) FROM PUBLIC, anon, authenticated, service_role;

-- ===== 4. Update public.get_sync_changes with GRN-family forward closure =====
DROP FUNCTION public.get_sync_changes(text, text, integer);

CREATE FUNCTION public.get_sync_changes(
  p_position text,
  p_copy text,
  p_limit integer DEFAULT 2000,
  p_after_reload boolean DEFAULT false
) RETURNS jsonb
 LANGUAGE plpgsql STABLE SECURITY DEFINER
 SET search_path = pg_catalog, public, pg_temp
 SET "TimeZone" = 'UTC'
AS $$
DECLARE
  c record; v_check jsonb; v_limit integer := LEAST(GREATEST(COALESCE(p_limit, 2000), 1), 2000);
  v_pos xid8; v_safe xid8 := pg_snapshot_xmin(pg_current_snapshot());
  v_rows warehouse_sync.change_log[]; v_cand warehouse_sync.change_log[]; v_last xid8; v_trunc boolean;
  v_take xid8[]; v_with_keys integer; v_first xid8; v_keys text[]; v_reload text[] := '{}'; v_end xid8; v_more boolean;
  v_grn_entities text[] := ARRAY['goodsreceived', 'goodsreceived_trl', 'grn_images', 'grn_rates', 'grn_lock', 'grn_replacements'];
  v_grns uuid[]; v_ahead warehouse_sync.change_log[]; v_extra text[];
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
  v_pos := p_position::xid8;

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

  IF v_trunc AND cardinality(v_cand) = 0 THEN
    -- One transaction alone holds more rows than a page: the caller reloads the entities it touched (never a split page).
    v_reload := ARRAY(SELECT DISTINCT a FROM (SELECT DISTINCT r.tbl FROM warehouse_sync.caller_log(c.role, c.customers, v_last,
                        warehouse_sync.next_xid(v_last), NULL) r) t, unnest(warehouse_sync.affected(t.tbl)) a
                      WHERE a = ANY (warehouse_sync.entities(c.role)) ORDER BY a);
    v_end := warehouse_sync.next_xid(v_last);
    v_more := true;
  ELSE
    -- Entries per transaction after the server's additions; whole transactions in id order while the page stays within the limit.
    WITH per AS (SELECT k.xid, count(*) AS n FROM warehouse_sync.expand(c.role, v_cand) k GROUP BY k.xid),
         cum AS (SELECT per.xid, sum(per.n) OVER (ORDER BY per.xid) AS s FROM per)
    SELECT (SELECT count(*) FROM per), (SELECT min(per.xid) FROM per),
           ARRAY(SELECT cum.xid FROM cum WHERE cum.s <= v_limit ORDER BY cum.xid)
      INTO v_with_keys, v_first, v_take;
    IF v_with_keys > 0 AND cardinality(v_take) = 0 THEN
      -- The first transaction alone gives more entries than a page.
      v_reload := ARRAY(SELECT DISTINCT k.e FROM warehouse_sync.expand(c.role, ARRAY(SELECT r FROM unnest(v_cand) r WHERE r.xid = v_first)) k
                        WHERE k.e <> 'money' ORDER BY k.e);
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

  RETURN jsonb_build_object('success', true, 'format', (SELECT s.format FROM warehouse_sync.state s), 'position', v_end::text,
    'as_of', warehouse_sync.as_of(v_safe), 'more', v_more, 'reload_all', NULL, 'reload', to_jsonb(v_reload),
    'changes', CASE WHEN v_keys IS NULL THEN '[]'::jsonb ELSE warehouse_sync.entries(c.role, c.profile, c.customers, v_keys) END);
END $$;

ALTER FUNCTION public.get_sync_changes(text, text, integer, boolean) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.get_sync_changes(text, text, integer, boolean) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_sync_changes(text, text, integer, boolean) TO authenticated, service_role;
COMMENT ON FUNCTION public.get_sync_changes(text, text, integer, boolean) IS
  'WH-297 / WH-418: what changed since a position, whole transactions per page with atomic GRN closure, or reload / reload_all.';

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

NOTIFY pgrst, 'reload schema';
