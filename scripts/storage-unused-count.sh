#!/usr/bin/env bash
# Counts the photo files that nothing uses any more, and their size (WH-769). It only reads: one query in a READ ONLY transaction, no file is
# opened, and nothing is deleted, moved or changed. It prints numbers only: no names, no file names, no numbers of papers.
#   WAREHOUSE_STATE_DIR=STATE npm run storage:unused
# A photo file is an object of the buckets grn-images and dispatch-images in the catalog (storage.objects), with the size the catalog gives.
# It counts as used when any of these names it, whatever the bucket and the state of the row:
#   - a photo of a GRN or a dispatch (grn_images, dispatch_images), an upload that is not finished yet included;
#   - a photo of a held item (held_item_photos), a rejected one included: held items are never deleted, and keep their photos.
# Shown apart, and not in the count: a file that only a stored link names (the image columns of GRNs, GRN lines, dispatches, order lines and
# customers), and a file sent in the last 24 hours that nothing names yet, which may still be on its way.
# Files on the disk that the catalog does not know are not seen here; npm run storage:check lists those.
# Exit 0: counted. Exit 2: the database could not be read (never reported as none).
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
(($# == 0)) || { echo 'Usage: npm run storage:unused   (no options; it only counts)' >&2; exit 2; }
# shellcheck source=scripts/operator-lock.sh
. "$ROOT/scripts/operator-lock.sh"
operator_state > /dev/null || exit 2

# VERBOSITY=sqlstate: a message of the database could quote a value; only its code is shown.
row="$(bash "$ROOT/scripts/compose.sh" exec -T db psql -X -qAt -F '|' -v ON_ERROR_STOP=1 -v VERBOSITY=sqlstate -U supabase_admin -d postgres <<'SQL'
SET statement_timeout = '10min';
BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;
WITH photo AS (
  SELECT o.bucket_id AS bucket, o.name, o.created_at,
         CASE WHEN o.metadata->>'size' ~ '^[0-9]{1,15}$' THEN (o.metadata->>'size')::bigint END AS size,
         COALESCE(substring(o.name FROM '^(?:headers|items)/([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})/'),
                  substring(o.name FROM '^([0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})/'))::uuid AS paper
  FROM storage.objects o
  WHERE o.bucket_id IN ('grn-images', 'dispatch-images')
), named AS (
  SELECT storage_path AS name FROM public.grn_images
  UNION SELECT storage_path FROM public.dispatch_images
  UNION SELECT path FROM public.held_item_photos
), link AS (
  -- The path in the bucket, out of a full address or a path as it was stored.
  SELECT DISTINCT ltrim(regexp_replace(split_part(l.url, '?', 1), '^.*(grn-images|dispatch-images)/', ''), '/') AS name
  FROM (
    SELECT gr_image_url::text FROM public.goodsreceived
    UNION ALL SELECT trl_img_url::text FROM public.goodsreceived_trl
    UNION ALL SELECT disp_image_url::text FROM public.dispatch
    UNION ALL SELECT grn_items_image_url FROM public.order_items
    UNION ALL SELECT unnest(image_urls) FROM public.customers
    UNION ALL SELECT unnest(document_urls) FROM public.customers
  ) l(url)
  WHERE l.url IS NOT NULL AND l.url <> ''
), loose AS (
  SELECT p.bucket, p.size, p.paper IS NOT NULL AS has_paper,
         (g.id IS NOT NULL OR d.id IS NOT NULL) AS paper_there,
         k.name IS NOT NULL AS linked,
         COALESCE(p.created_at > now() - interval '24 hours', false) AS fresh,
         COALESCE(p.created_at <= now() - interval '30 days', false) AS old
  FROM photo p
  LEFT JOIN link k ON k.name = p.name
  LEFT JOIN public.goodsreceived g ON p.bucket = 'grn-images' AND g.id = p.paper
  LEFT JOIN public.dispatch d ON p.bucket = 'dispatch-images' AND d.id = p.paper
  WHERE NOT EXISTS (SELECT 1 FROM named n WHERE n.name = p.name)
), unused AS (
  SELECT * FROM loose WHERE NOT linked AND NOT fresh
)
SELECT (SELECT count(*) FROM photo), (SELECT COALESCE(sum(size), 0) FROM photo),
       u.n, u.b, u.grn_n, u.grn_b, u.dispatch_n, u.dispatch_b, u.deleted_n, u.deleted_b, u.there_n, u.there_b, u.other_n, u.other_b, u.old_n, u.old_b,
       u.no_size, f.n, f.b, k.n, k.b
FROM (SELECT count(*) AS n, COALESCE(sum(size), 0) AS b,
             count(*) FILTER (WHERE bucket = 'grn-images') AS grn_n, COALESCE(sum(size) FILTER (WHERE bucket = 'grn-images'), 0) AS grn_b,
             count(*) FILTER (WHERE bucket = 'dispatch-images') AS dispatch_n, COALESCE(sum(size) FILTER (WHERE bucket = 'dispatch-images'), 0) AS dispatch_b,
             count(*) FILTER (WHERE has_paper AND NOT paper_there) AS deleted_n, COALESCE(sum(size) FILTER (WHERE has_paper AND NOT paper_there), 0) AS deleted_b,
             count(*) FILTER (WHERE paper_there) AS there_n, COALESCE(sum(size) FILTER (WHERE paper_there), 0) AS there_b,
             count(*) FILTER (WHERE NOT has_paper) AS other_n, COALESCE(sum(size) FILTER (WHERE NOT has_paper), 0) AS other_b,
             count(*) FILTER (WHERE old) AS old_n, COALESCE(sum(size) FILTER (WHERE old), 0) AS old_b,
             count(*) FILTER (WHERE size IS NULL) AS no_size
      FROM unused) u,
     (SELECT count(*) AS n, COALESCE(sum(size), 0) AS b FROM loose WHERE fresh AND NOT linked) f,
     (SELECT count(*) AS n, COALESCE(sum(size), 0) AS b FROM loose WHERE linked) k;
ROLLBACK;
SQL
)" || { echo 'The photo files could not be counted: the database could not be read. This is not a count of none.' >&2; exit 2; }
[[ "$row" =~ ^[0-9]+(\|[0-9]+){20}$ ]] || { echo 'The photo files could not be counted: the database gave no usable answer. This is not a count of none.' >&2; exit 2; }

IFS='|' read -r all_n all_b n b grn_n grn_b dispatch_n dispatch_b deleted_n deleted_b there_n there_b other_n other_b old_n old_b no_size fresh_n fresh_b link_n link_b <<<"$row"
line() { LC_ALL=C awk -v text="$1" -v n="$2" -v b="$3" 'BEGIN { printf "%-62s %9s %12.1f\n", text, n, b / 1048576 }'; }
echo "Photo files that nothing uses (a count, read-only), run at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
printf '%-62s %9s %12s\n' '' files MiB
line 'All photo files of GRNs, dispatches and held items' "$all_n" "$all_b"
line 'Used by no GRN, no dispatch and no held item' "$n" "$b"
line '  stored as a GRN photo' "$grn_n" "$grn_b"
line '  stored as a dispatch photo' "$dispatch_n" "$dispatch_b"
line '  their GRN or dispatch was deleted' "$deleted_n" "$deleted_b"
line '  their GRN or dispatch is there, the photo was taken off it' "$there_n" "$there_b"
line '  the paper cannot be told' "$other_n" "$other_b"
line '  sent more than 30 days ago' "$old_n" "$old_b"
echo 'Not in that count:'
line '  sent in the last 24 hours, may still be on its way' "$fresh_n" "$fresh_b"
line '  named only by a stored link' "$link_n" "$link_b"
((no_size == 0)) || echo "$no_size of the unused files have no size in the catalog; the real size is larger."
echo 'Nothing was deleted or changed.'
