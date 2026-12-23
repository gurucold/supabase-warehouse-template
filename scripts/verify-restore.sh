#!/usr/bin/env bash
# Restore a backup into a disposable, network-isolated database and compare integrity.
#   npm run db:verify-restore -- [--allow-unsigned] [--no-storage-tree] [--keep] [--restore-only] PATH_TO_BACKUP
#   npm run db:verify-restore -- --rm CONTAINER
# The backup signature is checked first with the backup key
# (WAREHOUSE_BACKUP_KEY_FILE, else $WAREHOUSE_STATE_DIR/config/backup.key).
# --allow-unsigned is only for when the backup key is lost.
# Formats v5 (storage.tar.gz) and v6 (a storage/ tree with a signed storage.manifest) are accepted. For v6 every file of
# the tree is hashed against the manifest; --no-storage-tree leaves that out and checks the chain only (signature, list,
# manifest), for a backup copy that does not hold the tree (the USB check unpacks only the small files).
# --restore-only stops after the restore: the comparison with the backup's integrity report and the object catalog is not made (the
# backup was compared when it went on the verified list; scripts/upgrade-rehearse.sh needs the data, and a newer release's report can
# differ from an older backup's for reasons that are not the backup's). The signature, the chain, the format and the restore itself
# are checked as always.
# --keep leaves the disposable container running after a successful verification and prints its name ("Kept disposable database: NAME"):
# the restored database is `warehouse_restore`, user supabase_admin, password disposable-restore-only, reachable only with
# `docker exec` (the container has no network). scripts/upgrade-rehearse.sh applies the migrations of the release an upgrade moves to
# to it. --rm CONTAINER removes such a container and its disk-backed data directory, and does nothing when it is already gone.
# A failed run always removes its container, with or without --keep.
# Optional environment:
#   WAREHOUSE_VERIFY_DATA_MB      size of the disposable data directory (default: from the dump sizes, at least 768)
#   WAREHOUSE_VERIFY_SIZE_FACTOR  restored size estimate per dump byte (default 10)
#   WAREHOUSE_VERIFY_MEMORY_MB    memory limit of the disposable container
#   WAREHOUSE_VERIFY_STORAGE      auto (default: memory when it fits and 2048 MiB stay free for the live services, else disk), tmpfs or disk
#   WAREHOUSE_VERIFY_SCRATCH_DIR  parent of the disk-backed data directory (default: $WAREHOUSE_STATE_DIR)
#   WAREHOUSE_DIAGNOSTICS_DIR     where a failed run leaves the container log (default: $WAREHOUSE_STATE_DIR/diagnostics)
#   TMPDIR                        where the copy of docker/volumes/db/00-bootstrap.sql is made (default /tmp). The container bind-mounts it, so
#                                 it must be a directory of the machine the Docker daemon runs on: a systemd unit with PrivateTmp=yes, or a
#                                 remote DOCKER_HOST, does not see it (the restore container then fails to start). Set TMPDIR to a directory
#                                 under the state in such a case.
set -euo pipefail
umask 077
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Same image, by digest, as docker/postgres/Dockerfile builds the production database from.
IMAGE="$(bash "$ROOT/scripts/db-image.sh")"
# usage [0]: with 0 (an explicit --help) the text goes to standard output and the exit status is 0; otherwise it is an error.
usage_text='Usage: npm run db:verify-restore -- [--allow-unsigned] [--no-storage-tree] [--keep] [--restore-only] PATH_TO_BACKUP   (--allow-unsigned: only for when the backup key is lost)
       npm run db:verify-restore -- --rm CONTAINER   (removes a container that --keep left)'
usage() { if [[ "${1:-}" == 0 ]]; then echo "$usage_text"; exit 0; fi; echo "$usage_text" >&2; exit 1; }
# --rm: remove a container that --keep left, with its data directory. Only a container of this script's name and label is touched.
remove_kept() {
  local name="${1:-}" label dir
  [[ "$name" =~ ^warehouse-restore-[0-9a-f]{12}$ ]] || { echo "Not the name of a disposable restore container: '$name'" >&2; exit 1; }
  docker inspect "$name" >/dev/null 2>&1 || exit 0
  label="$(docker inspect --format '{{index .Config.Labels "purpose"}}' "$name")"
  [[ "$label" == warehouse-restore-test ]] || { echo "$name is not a disposable restore container (it lacks the label purpose=warehouse-restore-test); not removed." >&2; exit 1; }
  dir="$(docker inspect --format '{{index .Config.Labels "warehouse.restore-disk-dir"}}' "$name")"
  if [[ -n "$dir" ]]; then
    # The rules for the directory come BEFORE anything is removed: the container is the only record of which directory is its own, and a
    # refusal after `docker rm` would leave a directory nobody can name. The directory belongs to the container's postgres user, so the
    # words of a refusal give the root command (the label is the container's own word: check the path by eye before running it).
    refuse() {
      echo "Not removing the data directory '$dir' ($1). The container $name is left as it is." >&2
      echo "If '$dir' is a leftover of this script, remove the container and the directory yourself: docker rm -f -v $name; sudo rm -rf -- '$dir'" >&2
      exit 1
    }
    [[ "$dir" == /* && "$(basename "$dir")" == .verify-restore.* && "/$dir/" != */../* ]] || refuse 'it is not one this script makes'
    # The directory is a real one (a link could lead the root `rm` anywhere) and sits directly in the place this script makes them (the
    # scratch directory, else the state), as far as the environment names one.
    [[ ! -L "$dir" ]] || refuse 'it is a symbolic link'
    roots=()
    [[ "${WAREHOUSE_VERIFY_SCRATCH_DIR:-}" != /* ]] || roots+=("${WAREHOUSE_VERIFY_SCRATCH_DIR%/}")
    [[ "${WAREHOUSE_STATE_DIR:-}" != /* ]] || roots+=("${WAREHOUSE_STATE_DIR%/}")
    if ((${#roots[@]})); then
      inside=no
      for root in "${roots[@]}"; do [[ "$(dirname "$dir")" == "$root" ]] && inside=yes; done
      [[ "$inside" == yes ]] || refuse "it is not directly in ${roots[*]}"
    fi
  fi
  docker rm -f -v "$name" >/dev/null
  if [[ -n "$dir" && -d "$dir" ]]; then
    docker run --rm --network none --user 0:0 --entrypoint /bin/rm -v "$dir:/scratch" "$IMAGE" -rf /scratch/data >/dev/null 2>&1 || true
    rm -rf -- "$dir" 2>/dev/null || echo "Could not remove the disposable data directory $dir; remove it with: sudo rm -rf $dir" >&2
  fi
  exit 0
}
allow_unsigned=false
BACKUP_TREE=check
keep=false
restore_only=false
backup=''
while (($#)); do
  case "$1" in
    --allow-unsigned) allow_unsigned=true ;;
    --no-storage-tree) BACKUP_TREE=skip ;;
    --keep) keep=true ;;
    --restore-only) restore_only=true ;;
    --rm) (($# == 2)) || usage; remove_kept "$2" ;;
    -h|--help) usage 0 ;;
    -*) echo "Unknown option: $1" >&2; usage ;;
    *) [[ -z "$backup" ]] || usage; backup="$1" ;;
  esac
  shift
done
[[ -n "$backup" ]] || backup="${WAREHOUSE_BACKUP_DIR:-}"
[[ -n "$backup" && -d "$backup" ]] || usage
for file in database.dump integrity.txt metadata.txt SHA256SUMS; do
  [[ -f "$backup/$file" ]] || { echo "Incomplete backup: missing $file" >&2; exit 1; }
done
# shellcheck source=scripts/backup-key.sh
source "$ROOT/scripts/backup-key.sh"
# shellcheck source=scripts/backup-image.sh
source "$ROOT/scripts/backup-image.sh"
# Formats v5 and v6 are accepted. A refusal needs no trust in metadata.txt, so this comes before the signature check.
[[ ! -L "$backup/metadata.txt" ]] || { echo 'Incomplete backup: missing metadata.txt' >&2; exit 1; }
backup_check_format "$backup" || exit 1
if [[ "$BACKUP_FORMAT" == warehouse-backup-v5 ]]; then
  [[ -f "$backup/storage.tar.gz" ]] || { echo 'Incomplete backup: missing storage.tar.gz' >&2; exit 1; }
else
  [[ -f "$backup/storage.manifest" ]] || { echo 'Incomplete backup: missing storage.manifest' >&2; exit 1; }
fi
backup_check_database_image "$backup" || exit 1
# Signature, then checksums (and, for v6, the storage tree against the manifest): nothing below reads the backup before this passes.
backup_authenticate "$backup" "$allow_unsigned" || exit 1
backup_check_layout "$backup" || exit 1
# shellcheck source=scripts/storage-schema.sh
source "$ROOT/scripts/storage-schema.sh"
storage_check_backup_head "$backup" || exit 1
for file in compose.env instance.json roles.txt storage_objects.txt; do
  [[ -f "$backup/$file" && ! -L "$backup/$file" ]] || { echo "Incomplete backup: missing $file" >&2; exit 1; }
  grep -Fq "  $file" "$backup/SHA256SUMS" || { echo "Backup checksum missing for $file" >&2; exit 1; }
done
# A v5 backup is always signed: backup_authenticate refused one whose signature file is gone while the
# backup key is available, and --allow-unsigned does not change that (scripts/backup-key.sh).
# Optional tunnel credential (scripts/tunnel.sh): only known regular files, each checksummed.
if [[ -e "$backup/tunnel" || -L "$backup/tunnel" ]]; then
  [[ -d "$backup/tunnel" && ! -L "$backup/tunnel" ]] || { echo 'Backup tunnel entry is not a directory.' >&2; exit 1; }
  while IFS= read -r -d '' entry; do
    file="${entry#"$backup/"}"
    [[ "$file" =~ ^tunnel/(config\.yml|credentials\.json|token)$ && -f "$entry" && ! -L "$entry" ]] || { echo "Unexpected entry in the backup tunnel directory: $file" >&2; exit 1; }
    grep -Fqx "$(cd "$backup" && sha256sum "$file")" "$backup/SHA256SUMS" || { echo "Backup checksum missing for $file" >&2; exit 1; }
  done < <(find "$backup/tunnel" -mindepth 1 -print0)
fi
# Optional central sign-in key set (scripts/backup.sh copies public/central-jwks.json): a regular,
# checksummed file when present. db:restore-host installs it, so what it installs must be what was signed.
if [[ -e "$backup/central-jwks.json" || -L "$backup/central-jwks.json" ]]; then
  [[ -f "$backup/central-jwks.json" && ! -L "$backup/central-jwks.json" ]] || { echo 'Backup entry central-jwks.json is not a regular file.' >&2; exit 1; }
  grep -Fqx "$(cd "$backup" && sha256sum central-jwks.json)" "$backup/SHA256SUMS" || { echo 'Backup checksum missing for central-jwks.json' >&2; exit 1; }
fi
# Optional letterhead image (scripts/backup.sh copies public/letterhead.jpg and letterhead.png): each a regular, checksummed file
# when present. A backup written before backups carried it has none, which is fine (plain PDFs).
for letterhead in letterhead.jpg letterhead.png; do
  if [[ -e "$backup/$letterhead" || -L "$backup/$letterhead" ]]; then
    [[ -f "$backup/$letterhead" && ! -L "$backup/$letterhead" ]] || { echo "Backup entry $letterhead is not a regular file." >&2; exit 1; }
    grep -Fqx "$(cd "$backup" && sha256sum "$letterhead")" "$backup/SHA256SUMS" || { echo "Backup checksum missing for $letterhead" >&2; exit 1; }
  fi
done
# Optional server key of the encrypted warehouse network (scripts/backup.sh copies config/lan-encryption/private.key), the same way. A backup
# written before there was one has none, which is fine: the state keeps its key, or gets a new one.
if [[ -e "$backup/lan-server.key" || -L "$backup/lan-server.key" ]]; then
  [[ -f "$backup/lan-server.key" && ! -L "$backup/lan-server.key" ]] || { echo 'Backup entry lan-server.key is not a regular file.' >&2; exit 1; }
  grep -Fqx "$(cd "$backup" && sha256sum lan-server.key)" "$backup/SHA256SUMS" || { echo 'Backup checksum missing for lan-server.key' >&2; exit 1; }
fi
# Same catalog projection as scripts/backup.sh: <bucket>/<name>/<version> in byte order.
catalog_query="SELECT p FROM (SELECT bucket_id||'/'||name||COALESCE('/'||version,'') AS p FROM storage.objects) s ORDER BY p COLLATE \"C\""

scratch=$(mktemp -d "${TMPDIR:-/tmp}/warehouse-restore.XXXXXX")
container="warehouse-restore-$(openssl rand -hex 6)"
created=false
kept=false
disk_dir=''
# A failed run keeps the evidence: the container log, its state and the database
# sessions are saved before the disposable container is removed.
save_diagnostics() {
  local base dir
  base="${WAREHOUSE_DIAGNOSTICS_DIR:-}"
  if [[ -z "$base" && "${WAREHOUSE_STATE_DIR:-}" == /* && -d "${WAREHOUSE_STATE_DIR:-}" ]]; then base="$WAREHOUSE_STATE_DIR/diagnostics"; fi
  [[ -n "$base" ]] || base="${TMPDIR:-/tmp}/warehouse-diagnostics"
  dir="$base/verify-restore-$(date -u +%Y%m%dT%H%M%SZ)-${container#warehouse-restore-}"
  mkdir -p -m 700 "$dir" 2>/dev/null || return 0
  docker logs --tail 400 "$container" > "$dir/container.log" 2>&1 || true
  docker inspect --format '{{json .State}}' "$container" > "$dir/container-state.json" 2>/dev/null || true
  docker exec -e PGPASSWORD=disposable-restore-only "$container" psql -X -A -U supabase_admin -d postgres \
    -c 'SELECT pid, backend_type, datname, usename, state, wait_event_type, wait_event, backend_start, left(query, 200) AS query FROM pg_stat_activity ORDER BY backend_start' \
    > "$dir/pg_stat_activity.txt" 2>&1 || true
  echo "Restore verification failed. Container log, state and database sessions were saved in $dir" >&2
  if grep -Eq 'No space left on device|Check free disk space|could not extend file' "$dir/container.log" 2>/dev/null; then
    echo "The disposable database ran out of space: its data directory was ${data_mb:-?} MiB (${sized:-default}) on ${storage:-?}. This says nothing about the backup. Repeat with a larger WAREHOUSE_VERIFY_DATA_MB or WAREHOUSE_VERIFY_SIZE_FACTOR." >&2
  fi
  echo 'Sessions at the time of the failure (pid|backend|database|state):' >&2
  docker exec -e PGPASSWORD=disposable-restore-only "$container" psql -X -A -t -U supabase_admin -d postgres \
    -c 'SELECT pid, backend_type, datname, state FROM pg_stat_activity ORDER BY backend_start' >&2 2>/dev/null || echo '  (the database did not answer)' >&2
}
cleanup() {
  local status=$?
  trap - EXIT
  if [[ "$created" == true && "$kept" != true ]]; then
    if ((status != 0)); then save_diagnostics || true; fi
    docker rm -f -v "$container" >/dev/null 2>&1 || true
  fi
  if [[ "$kept" != true && -n "$disk_dir" && -d "$disk_dir" ]]; then
    # PostgreSQL files belong to the container's postgres user, so the image removes them.
    docker run --rm --network none --user 0:0 --entrypoint /bin/rm -v "$disk_dir:/scratch" "$IMAGE" -rf /scratch/data >/dev/null 2>&1 || true
    rm -rf -- "$disk_dir" 2>/dev/null || echo "Could not remove the disposable data directory $disk_dir; remove it with: sudo rm -rf $disk_dir" >&2
  fi
  rm -rf "$scratch"
  exit "$status"
}
trap cleanup EXIT

# The storage is listed, never copied: restore.sh does the extraction. v5: SHA256SUMS already vouches for the
# archive's bytes; each listing is read to its end. A `tar | grep -q` pipeline under pipefail answers "no match" when
# grep stops at an early match and tar dies of SIGPIPE, which let a link through.
# v6: backup_authenticate proved the tree (no links or special files, exactly the files storage.manifest lists, every
# hash), so the manifest is the listing.
if [[ "$BACKUP_FORMAT" == warehouse-backup-v5 ]]; then
  tar -tzf "$backup/storage.tar.gz" > "$scratch/archive_names.txt"
  if grep -Eq '(^/|(^|/)\.\.(/|$))' "$scratch/archive_names.txt"; then
    echo 'Unsafe path in storage archive.' >&2
    exit 1
  fi
  entry_types="$(tar -tvzf "$backup/storage.tar.gz" | cut -c1 | LC_ALL=C sort -u | tr -d '\n')"
  if [[ -n "${entry_types//[d-]/}" ]]; then
    echo 'Storage archive contains a link or special file; refusing unsafe extraction.' >&2
    exit 1
  fi
  sed -n 's#^\./##; /[^/]$/p' "$scratch/archive_names.txt" > "$scratch/archive_files.txt"
  rm -f -- "$scratch/archive_names.txt"
  storage_what='storage.tar.gz'
  storage_safety='storage archive safety'
else
  sed -n 's/^[0-9a-f]\{64\}  //p' "$backup/storage.manifest" > "$scratch/archive_files.txt"
  storage_what='the storage tree (storage.manifest)'
  storage_safety='storage tree'
fi

# Size the disposable database from the backup. The restored cluster holds the
# initialized image, the database with its rebuilt indexes and the WAL the
# load writes, so the dump size is multiplied and the WAL allowance added.
natural() { [[ "$2" =~ ^[1-9][0-9]*$ ]] || { echo "$1 must be a positive whole number: $2" >&2; exit 1; }; }
mib() { echo $(( ($1 + 1048575) / 1048576 )); }
dump_bytes="$(stat -c %s -- "$backup/database.dump")"
dump_mb="$(mib "$dump_bytes")"
factor="${WAREHOUSE_VERIFY_SIZE_FACTOR:-10}"; natural WAREHOUSE_VERIFY_SIZE_FACTOR "$factor"
estimate_mb=$((dump_mb * factor))
wal_mb=$((estimate_mb < 1024 ? estimate_mb : 1024))
data_mb=$((256 + estimate_mb + wal_mb))
((data_mb >= 768)) || data_mb=768
sized="dumps of $dump_mb MiB x $factor, plus WAL and the empty cluster"
if [[ -n "${WAREHOUSE_VERIFY_DATA_MB:-}" ]]; then natural WAREHOUSE_VERIFY_DATA_MB "$WAREHOUSE_VERIFY_DATA_MB"; data_mb="$WAREHOUSE_VERIFY_DATA_MB"; sized='WAREHOUSE_VERIFY_DATA_MB'; fi
storage="${WAREHOUSE_VERIFY_STORAGE:-auto}"
[[ "$storage" == auto || "$storage" == tmpfs || "$storage" == disk ]] || { echo "WAREHOUSE_VERIFY_STORAGE must be auto, tmpfs or disk: $storage" >&2; exit 1; }
tmpfs_memory_mb=$((data_mb + 256))
available_mb="$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null || true)"
[[ "$available_mb" =~ ^[0-9]+$ ]] || available_mb=0
scratch_parent="${WAREHOUSE_VERIFY_SCRATCH_DIR:-}"
if [[ -z "$scratch_parent" && "${WAREHOUSE_STATE_DIR:-}" == /* ]]; then scratch_parent="$WAREHOUSE_STATE_DIR"; fi
if [[ "$storage" == auto ]]; then
  # The live database and the services run on this machine meanwhile: memory is taken only when this much of it stays free.
  if ((tmpfs_memory_mb + 2048 <= available_mb)); then storage=tmpfs; else storage=disk; fi
elif [[ "$storage" == tmpfs ]] && ((tmpfs_memory_mb > available_mb)); then
  echo "Restore verification needs a $data_mb MiB in-memory database ($sized) and $tmpfs_memory_mb MiB of memory, but only $available_mb MiB are available. Use WAREHOUSE_VERIFY_STORAGE=disk, or free memory." >&2
  exit 1
fi
if [[ "$storage" == tmpfs ]]; then
  memory_mb="$tmpfs_memory_mb"
  data_args=(--tmpfs "/var/lib/postgresql/data:rw,size=${data_mb}m" -e PGDATA=/var/lib/postgresql/data)
else
  memory_mb=1024
  if [[ -z "$scratch_parent" ]]; then
    echo "Restore verification needs a $data_mb MiB database ($sized); $tmpfs_memory_mb MiB of memory with 2048 MiB left over for the live services are not available ($available_mb MiB free), and no directory is set for a disk-backed run. Set WAREHOUSE_STATE_DIR or WAREHOUSE_VERIFY_SCRATCH_DIR." >&2
    exit 1
  fi
  [[ "$scratch_parent" == /* && -d "$scratch_parent" && -w "$scratch_parent" ]] || { echo "The directory for the disk-backed restore verification is not a writable absolute directory: $scratch_parent" >&2; exit 1; }
  free_mb="$(df -B1M --output=avail -- "$scratch_parent" | tail -n1 | tr -d ' ')"
  if ((free_mb < data_mb + 64)); then
    echo "Restore verification needs $data_mb MiB for the disposable database ($sized) but only $free_mb MiB are free in $scratch_parent. Free space there, or point WAREHOUSE_VERIFY_SCRATCH_DIR at a directory with room." >&2
    exit 1
  fi
fi
if [[ -n "${WAREHOUSE_VERIFY_MEMORY_MB:-}" ]]; then natural WAREHOUSE_VERIFY_MEMORY_MB "$WAREHOUSE_VERIFY_MEMORY_MB"; memory_mb="$WAREHOUSE_VERIFY_MEMORY_MB"; fi
echo "Restore verification: disposable database of $data_mb MiB ($sized) on $storage, memory limit $memory_mb MiB."

# Every catalogued object must be present in the archive or tree. Storage keeps files
# under a tenant prefix, so a catalog entry is matched as a path suffix.
# Archive files without a catalog entry are reported but do not fail.
awk -v missing="$scratch/missing_objects.txt" -v extra="$scratch/extra_files.txt" '
  FILENAME == ARGV[1] { if (length($0)) want[$0] = 1; next }
  {
    n = split($0, parts, "/"); suffix = ""; hit = 0
    for (i = n; i >= 1; i--) {
      suffix = (i == n) ? parts[i] : parts[i] "/" suffix
      if (suffix in want) { found[suffix] = 1; hit = 1; break }
    }
    if (!hit) print $0 > extra
  }
  END { for (entry in want) if (!(entry in found)) print entry > missing }
' "$backup/storage_objects.txt" "$scratch/archive_files.txt"
if [[ -s "$scratch/missing_objects.txt" ]]; then
  echo "Catalogued storage objects are missing from $storage_what:" >&2
  sort "$scratch/missing_objects.txt" >&2
  exit 1
fi
if [[ -s "$scratch/extra_files.txt" ]]; then
  echo "Warning: $(wc -l < "$scratch/extra_files.txt") archived storage file(s) have no catalog entry (first 20 shown):" >&2
  sort "$scratch/extra_files.txt" | head -n 20 >&2
fi

if [[ "$storage" == disk ]]; then
  disk_dir="$(mktemp -d "$scratch_parent/.verify-restore.XXXXXX")"
  mkdir -m 700 "$disk_dir/data"
  data_args=(-v "$disk_dir/data:/var/lib/postgresql/data" -e PGDATA=/var/lib/postgresql/data)
fi
# The init scripts run as the image's postgres user, so the file it reads must be world-readable whatever the umask of the caller
# (this script's own is 077, and so is the one of an operator whose tree was unpacked by git archive): it is mounted from a 0644 copy.
install -m 0644 -- "$ROOT/docker/volumes/db/00-bootstrap.sql" "$scratch/00-bootstrap.sql"
# A caller that runs several verifications at once (tests/verify-restore-drill.sh) names its run, to find its own containers by it.
run_label=()
[[ -z "${WAREHOUSE_RESTORE_RUN_ID:-}" ]] || run_label=(--label "warehouse.restore-run=$WAREHOUSE_RESTORE_RUN_ID")
docker run -d --pull missing --name "$container" --label purpose=warehouse-restore-test --label "warehouse.restore-disk-dir=$disk_dir" \
  ${run_label[@]+"${run_label[@]}"} \
  --network none --memory "${memory_mb}m" --cpus 1 \
  "${data_args[@]}" \
  -e JWT_SECRET=isolated-restore-secret-not-for-deployment-12345 -e JWT_EXP=3600 \
  -e AUTH_MODE=disabled -e APP_ENV=verification \
  -e POSTGRES_USER=supabase_admin -e POSTGRES_DB=postgres -e POSTGRES_PASSWORD=disposable-restore-only \
  -e POSTGRES_INITDB_ARGS=--locale=en_US.UTF-8 \
  -v "$scratch/00-bootstrap.sql:/docker-entrypoint-initdb.d/00-bootstrap.sql:ro" \
  "$IMAGE" >/dev/null
created=true
ready=false
for ((i=0; i<60; i++)); do
  # The image's temporary server answers while the bootstrap still runs: wait for the end of init, then for the real server.
  init_log="$(docker logs "$container" 2>&1 || true)"
  if [[ "$init_log" == *'PostgreSQL init process complete; ready for start up'* ]] \
    && docker exec "$container" pg_isready -U supabase_admin -d postgres -h 127.0.0.1 >/dev/null 2>&1; then ready=true; break; fi
  # A container that has already exited will not become ready.
  [[ "$(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || true)" != false ]] || break
  sleep 2
done
[[ "$ready" == true ]] || { echo "Restore database did not start (data directory of $data_mb MiB on $storage, memory limit $memory_mb MiB)." >&2; exit 1; }
# The logical dump preserves ACLs. The bootstrap above made the roles, role settings (the search_path that finds
# extensions.digest) and schemas the stack needs; a role that a backup names and the bootstrap does not make
# is recreated here so pg_restore verifies the original ACLs.
docker cp "$backup/roles.txt" "$container:/tmp/roles.txt"
docker exec -i -e PGPASSWORD=disposable-restore-only "$container" \
  psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d postgres <<'SQL'
CREATE TEMP TABLE restore_roles (role_name name NOT NULL);
\copy restore_roles(role_name) FROM '/tmp/roles.txt'
DO $$
DECLARE missing_role name;
BEGIN
FOR missing_role IN SELECT role_name FROM restore_roles LOOP
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = missing_role) THEN
    EXECUTE format('CREATE ROLE %I NOLOGIN', missing_role);
  END IF;
END LOOP;
END $$;
SQL
docker cp "$backup/database.dump" "$container:/tmp/database.dump"
# template0, never template1: the image's own start-up sessions attach to template1
# and CREATE DATABASE refuses a template that anyone is connected to. template0
# accepts no connections, and a dump restores completely into a copy of it.
docker exec -e PGPASSWORD=disposable-restore-only "$container" createdb \
  -U supabase_admin -T template0 warehouse_restore
# Every entry of the dump is replayed: a backup of this version holds no extension that needs preloading.
docker exec "$container" sh -c "pg_restore -l /tmp/database.dump > /tmp/restore.list"
# The dump header names the server it came from. A dump of an earlier major version holds the earlier
# schema and roles (the image label of metadata.txt is not enough: it describes the checkout, not the dumped server).
# Below 17 needs the baseline reload; above the major of the pin cannot be restored by this checkout.
dumped_from="$(docker exec "$container" sh -c "sed -n 's/^;[[:space:]]*Dumped from database version: //p' /tmp/restore.list | head -n 1")"
dumped_major="${dumped_from%%.*}"
if [[ ! "$dumped_major" =~ ^[0-9]+$ ]] || ((dumped_major < 17)); then
  echo "Refusing: the database dump was made by PostgreSQL '${dumped_from:-unknown}', before PostgreSQL 17. Restore it with the release tagged migrations-pre-baseline, then reload the data into this version (docs/OPERATOR_INSTALL.md, \"Baseline reload\")." >&2
  exit 1
fi
pin_major="${IMAGE#postgres:}"; pin_major="${pin_major%%[!0-9]*}"
if ((dumped_major > pin_major)); then
  echo "Refusing: the database dump was made by PostgreSQL '$dumped_from', a newer major than the $pin_major this checkout runs. A dump cannot be restored on an older server: check out the release the backup was made with, or a newer one." >&2
  exit 1
fi
docker exec -e PGPASSWORD=disposable-restore-only "$container" pg_restore \
  -U supabase_admin -d warehouse_restore --no-owner --clean --if-exists \
  --no-acl --section=pre-data --exit-on-error -L /tmp/restore.list /tmp/database.dump
docker exec -e PGPASSWORD=disposable-restore-only "$container" pg_restore \
  -U supabase_admin -d warehouse_restore --no-owner --no-acl \
  --section=data --exit-on-error -L /tmp/restore.list /tmp/database.dump
docker exec -e PGPASSWORD=disposable-restore-only "$container" pg_restore \
  -U supabase_admin -d warehouse_restore --no-owner --no-acl \
  --section=post-data --exit-on-error -L /tmp/restore.list /tmp/database.dump
# Replay ACLs only after all objects exist.
acl_awk='$1 ~ /^[0-9]+;$/ && ($4 == "ACL" || ($4 == "DEFAULT" && $5 == "ACL")) { print }'
docker exec "$container" sh -c 'awk "$1" /tmp/restore.list > /tmp/acl.list && [ -s /tmp/acl.list ]' sh "$acl_awk" \
  || { echo 'Refusing: the database dump lists no privileges (ACL entries).' >&2; exit 1; }
docker exec -e PGPASSWORD=disposable-restore-only "$container" pg_restore \
  -U supabase_admin -d warehouse_restore --no-owner -L /tmp/acl.list \
  --exit-on-error /tmp/database.dump
# A backup made before the pooler became optional also holds _supabase.dump: it is not replayed (the pooler writes its
# tenant again when it starts).
if [[ -e "$backup/_supabase.dump" ]]; then
  echo 'Note: the backup contains _supabase.dump (the pooler tenant). It is skipped: the pooler recreates its tenant when it starts.'
fi
if [[ "$restore_only" == true ]]; then
  compared='database restore (the integrity comparison was not asked for)'
else
  docker exec -i -e PGPASSWORD=disposable-restore-only "$container" \
    psql -X -q -v ON_ERROR_STOP=1 -U supabase_admin -d warehouse_restore \
    < "$ROOT/scripts/backup-integrity.sql" > "$scratch/integrity.txt"
  storage_integrity_align "$backup/integrity.txt" "$scratch/integrity.txt"
  diff -u "$backup/integrity.txt" "$scratch/integrity.txt"
  # The restored catalog must list exactly what the backup catalogued, and the
  # storage listing above already proved every entry has a file.
  docker exec -e PGPASSWORD=disposable-restore-only "$container" \
    psql -X -A -t -v ON_ERROR_STOP=1 -U supabase_admin -d warehouse_restore \
    -c "$catalog_query" > "$scratch/storage_objects.txt"
  diff -u "$backup/storage_objects.txt" "$scratch/storage_objects.txt"
  compared='database restore, and integrity comparison'
fi
if [[ "$BACKUP_SIGNED" == true ]]; then
  echo "Backup signature, checksums, $storage_safety, $compared passed."
else
  echo "Backup checksums, $storage_safety, $compared passed. The backup is UNSIGNED: its origin was not proven."
fi
if [[ "$keep" == true ]]; then
  kept=true
  echo "Kept disposable database: $container (database warehouse_restore, user supabase_admin; remove it with: bash scripts/verify-restore.sh --rm $container)"
fi
