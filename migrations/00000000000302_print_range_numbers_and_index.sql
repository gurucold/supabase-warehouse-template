-- Migration 302 (topic "print_range_numbers_and_index", WH-744): a GRN print range compares numbers as numbers, one dispatch is found through
-- an index, and the old cancel function only refuses. Faults W4, L19 and S34 of the backend review.
--
--  1. get_grn_range_for_print compared gr_no as text: 9998 to 10002 found nothing, and 1200 to 1210 also printed 12000 to 12099. It now reads a
--     number as migration 151 reads a dispatch number: <what stands in front><digits><letters>. When both ends have the same front, a GRN is in
--     the range when its front is that one and its (number, letters) lies between the ends. What stands in front may be any text that ends in
--     no digit, so a year or a prefix with "/" works (GRN/26-27/0998 to GRN/26-27/1002). Ends that do not read so, or with different fronts,
--     are compared as text, as before. The same number typed twice prints that number only (0012 is not 12). Capital and small letters count
--     the same, and spaces around a typed number do not count.
--  2. get_dispatch_range_for_print read every dispatch, with a regular expression on each. It now finds the rows first, through an index on the
--     front and the number, and builds the answer for those only. The front may hold "/" and digits here too; for numbers of letters, digits
--     and letters the rows and their order are the same as before.
--  3. The two indexes hold only what can be printed: not deleted, not imported.
--  4. cancel_print_job(uuid) marked a job as cancelled while the paper came out, and nothing corrected the row. The app stops a job with the
--     function cancel-print-job since migration 151, but the oldest app still allowed calls the old one. So it stays, reads and changes
--     nothing and refuses everybody, with an error: that app looks at the HTTP status only and would show an answer {success: false} as
--     "cancelled". It asks no guard, so its entry in authorize_rpc goes (migrations/definitions/00_authorize_rpc.sql). A later migration
--     drops it when the minimum app version (app-compat.json) has passed the builds that call it.
--
-- Signatures, grants, limit and the shape of the answers do not change. get_invoice_range_for_print compares integers already.
-- Run twice, the patch fails on its count check. The pg_temp helper is dropped at the end.

CREATE INDEX IF NOT EXISTS idx_goodsreceived_print_no ON public.goodsreceived (
  ((regexp_match(upper(btrim(gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[1]),
  (((regexp_match(upper(btrim(gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric)
) WHERE import_batch_id IS NULL AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_dispatch_print_no ON public.dispatch (
  ((regexp_match(upper(btrim(disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[1]),
  (((regexp_match(upper(btrim(disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric)
) WHERE import_batch_id IS NULL AND deleted_at IS NULL;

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

SELECT pg_temp.patch_function('public.get_grn_range_for_print(text, text, integer)'::regprocedure, ARRAY[
$m$DECLARE
    v_result jsonb;$m$,
$m$BEGIN
    WITH grn_data AS ($m$,
$m$        WHERE gr.deleted_at IS NULL  -- Migration 194 (WH-186): a deleted GRN is never printed.
          AND gr.import_batch_id IS NULL  -- Migration 191 (WH-180): an imported GRN prints through its own PDF.
          AND gr.gr_no >= start_gr_no
          AND gr.gr_no <= end_gr_no
        ORDER BY gr.gr_no
        LIMIT limit_count
$m$,
$m$            ) ORDER BY gwt.gr_no
$m$
], ARRAY[
$m$DECLARE
    -- Migration 302 (WH-744): a number is what stands in front, digits, letters; a range over one front compares the digits as a number.
    v_start text := upper(btrim(start_gr_no));
    v_end   text := upper(btrim(end_gr_no));
    v_sm    text[] := regexp_match(upper(btrim(start_gr_no)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$');
    v_em    text[] := regexp_match(upper(btrim(end_gr_no)),   '^(|.*[^0-9])([0-9]+)([A-Z]*)$');
    v_ids   uuid[];  -- the GRNs to print, in their order
    v_result jsonb;$m$,
$m$BEGIN
    IF v_sm IS NOT NULL AND v_em IS NOT NULL AND v_sm[1] = v_em[1] THEN
        -- The first three conditions are those of idx_goodsreceived_print_no, written as the index has them.
        SELECT array_agg(x.id ORDER BY x.num, x.sfx, x.gr_no) INTO v_ids FROM (
            SELECT gr.id, gr.gr_no,
                   ((regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric AS num,
                   (regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3] AS sfx
            FROM goodsreceived gr
            WHERE gr.deleted_at IS NULL  -- Migration 194 (WH-186): a deleted GRN is never printed.
              AND gr.import_batch_id IS NULL  -- Migration 191 (WH-180): an imported GRN prints through its own PDF.
              AND (regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[1] = v_sm[1]
              AND ((regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric >= v_sm[2]::numeric
              AND ((regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric <= v_em[2]::numeric
              AND (((regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric,
                   (regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3]) >= (v_sm[2]::numeric, v_sm[3])
              AND (((regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric,
                   (regexp_match(upper(btrim(gr.gr_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3]) <= (v_em[2]::numeric, v_em[3])
              AND (v_start <> v_end OR upper(btrim(gr.gr_no::text)) = v_start)  -- one number typed twice is that number, not 0012 for 12
            ORDER BY num, sfx, gr.gr_no
            LIMIT limit_count) x;
    ELSE
        SELECT array_agg(x.id ORDER BY x.gr_no) INTO v_ids FROM (
            SELECT gr.id, gr.gr_no
            FROM goodsreceived gr
            WHERE gr.deleted_at IS NULL
              AND gr.import_batch_id IS NULL
              AND upper(btrim(gr.gr_no::text)) >= v_start
              AND upper(btrim(gr.gr_no::text)) <= v_end
            ORDER BY gr.gr_no
            LIMIT limit_count) x;
    END IF;

    WITH grn_data AS ($m$,
$m$        WHERE gr.id = ANY (v_ids)
$m$,
$m$            ) ORDER BY array_position(v_ids, gwt.grn_id)
$m$
]);

SELECT pg_temp.patch_function('public.get_dispatch_range_for_print(text, text, integer)'::regprocedure, ARRAY[
$m$    v_sm    text[] := regexp_match(upper(btrim(start_disp_no)), '^([A-Z]*)([0-9]+)([A-Z]*)$');
    v_em    text[] := regexp_match(upper(btrim(end_disp_no)),   '^([A-Z]*)([0-9]+)([A-Z]*)$');
$m$,
$m$    WITH parsed AS (
        SELECT d.*, regexp_match(upper(btrim(d.disp_no)), '^([A-Z]*)([0-9]+)([A-Z]*)$') AS m
        FROM dispatch d
        WHERE d.import_batch_id IS NULL  -- Migration 191 (WH-180): an imported dispatch prints through its own PDF.
          AND d.deleted_at IS NULL  -- Migration 191 (WH-189): a deleted dispatch is never printed (as migration 194 for GRNs).
    ),$m$,
$m$        WHERE CASE WHEN v_natural THEN
                  p.m IS NOT NULL
                  AND p.m[1] = v_sm[1]
                  AND (p.m[2]::numeric, p.m[3]) >= (v_sm[2]::numeric, v_sm[3])
                  AND (p.m[2]::numeric, p.m[3]) <= (v_em[2]::numeric, v_em[3])
              ELSE
                  upper(btrim(p.disp_no)) >= v_start
                  AND upper(btrim(p.disp_no)) <= v_end
              END
        ORDER BY sort_pfx, sort_num, sort_sfx, btrim(p.disp_no)
        LIMIT limit_count
$m$
], ARRAY[
$m$    -- Migration 302 (WH-744): what stands in front of the digits may hold "/" and digits (a year), as for GRNs.
    v_sm    text[] := regexp_match(upper(btrim(start_disp_no)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$');
    v_em    text[] := regexp_match(upper(btrim(end_disp_no)),   '^(|.*[^0-9])([0-9]+)([A-Z]*)$');
    v_ids   uuid[];  -- the dispatches to print
$m$,
$m$    IF v_natural THEN
        -- Migration 302 (WH-744): the rows first, through idx_dispatch_print_no: the first three conditions are written as the index has them.
        SELECT array_agg(x.id) INTO v_ids FROM (
            SELECT d.id
            FROM dispatch d
            WHERE d.import_batch_id IS NULL  -- Migration 191 (WH-180): an imported dispatch prints through its own PDF.
              AND d.deleted_at IS NULL  -- Migration 191 (WH-189): a deleted dispatch is never printed (as migration 194 for GRNs).
              AND (regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[1] = v_sm[1]
              AND ((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric >= v_sm[2]::numeric
              AND ((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric <= v_em[2]::numeric
              AND (((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric,
                   (regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3]) >= (v_sm[2]::numeric, v_sm[3])
              AND (((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric,
                   (regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3]) <= (v_em[2]::numeric, v_em[3])
            ORDER BY ((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric,
                     (regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3], btrim(d.disp_no)
            LIMIT limit_count) x;
    ELSE
        SELECT array_agg(x.id) INTO v_ids FROM (
            SELECT d.id
            FROM dispatch d
            WHERE d.import_batch_id IS NULL
              AND d.deleted_at IS NULL
              AND upper(btrim(d.disp_no)) >= v_start
              AND upper(btrim(d.disp_no)) <= v_end
            ORDER BY COALESCE((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[1], upper(btrim(d.disp_no))),
                     COALESCE(((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[2])::numeric, -1),
                     COALESCE((regexp_match(upper(btrim(d.disp_no::text)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$'))[3], ''), btrim(d.disp_no)
            LIMIT limit_count) x;
    END IF;

    WITH parsed AS (
        SELECT d.*, regexp_match(upper(btrim(d.disp_no)), '^(|.*[^0-9])([0-9]+)([A-Z]*)$') AS m
        FROM dispatch d
        WHERE d.id = ANY (v_ids)
    ),$m$,
$m$        ORDER BY sort_pfx, sort_num, sort_sfx, btrim(p.disp_no)
$m$
]);

DROP FUNCTION pg_temp.patch_function(regprocedure, text[], text[]);

-- SECURITY DEFINER like every function a signed-in session may run (tests/direct_write_guard.sql).
CREATE OR REPLACE FUNCTION public.cancel_print_job(p_print_job_id uuid) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
BEGIN
    RAISE EXCEPTION 'This version of the app cannot cancel a print job' USING ERRCODE = '42501';
END;
$$;

ALTER FUNCTION public.cancel_print_job(uuid) OWNER TO supabase_admin;
REVOKE ALL ON FUNCTION public.cancel_print_job(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_print_job(uuid) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
